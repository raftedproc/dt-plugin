#include "applier.h"
#include "big_transaction.h"
#include "ddl.h"
#include "skip_ddl.h"
#include "ddl_recovery.h"
#include "events.h"
#include "names.h"
#include "table_filter.h"
#include "plugin.h"
#include "thd_memory.h"
#include "engine_stage.h"
#include "native_stage.h"

#include <mysql/service_sql.h>
#include <mysqld_error.h>

#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <exception>
#include <ctime>
#include <functional>
#include <iterator>
#include <limits>
#include <map>
#include <memory>
#include <optional>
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
void KeepFailure(std::exception_ptr &failure, const std::exception_ptr &error)
{
  if (error && (!failure || (LockFailure(failure) && !LockFailure(error)))) failure = error;
}
void Require(bool ok, const char *message)
{
  if (!ok) throw std::runtime_error(std::string("CDC applier: ") + message);
}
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
void CommitHook()
{
  static const std::string marker = [] {
    const char *value = std::getenv("DUCKDB_DT_TEST_COMMIT_FAIL");
    return value ? std::string(value) : std::string();
  }();
  static const uint64_t sleep_us = [] {
    const char *value = std::getenv("DUCKDB_DT_TEST_COMMIT_SLEEP_US");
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
  throw std::runtime_error("CDC applier: injected COMMIT failure (DUCKDB_DT_TEST_COMMIT_FAIL)");
}
void ApplyHook()
{
  const char *value = std::getenv("DUCKDB_DT_TEST_APPLY_SLEEP");
  if (!value || !*value) return;
  FILE *file = fopen(value, "r");
  if (!file) return;
  unsigned long long micros = 0;
  if (fscanf(file, "%llu", &micros) != 1) micros = 0;
  fclose(file);
  unlink(value);
  std::this_thread::sleep_for(std::chrono::microseconds(micros));
}
void InjectHook()
{
  const char *value = std::getenv("DUCKDB_DT_TEST_INJECT_SLEEP");
  if (!value || !*value) return;
  FILE *file = fopen(value, "r");
  if (!file) return;
  unsigned long long micros = 0;
  char mode[8] = {};
  if (fscanf(file, "%llu %7s", &micros, mode) < 1) micros = 0;
  fclose(file);
  unlink(value);
  std::this_thread::sleep_for(std::chrono::microseconds(micros));
  if (std::string(mode) == "fail")
    throw std::runtime_error("CDC applier: injected injection failure (DUCKDB_DT_TEST_INJECT_SLEEP)");
}
bool ClearHook(std::string &error)
{
  const char *value = std::getenv("DUCKDB_DT_TEST_CLEAR_FAIL");
  if (!value || !*value) return false;
  struct stat info
  {
  };
  if (stat(value, &info) != 0) return false;
  unlink(value);
  error = "injected stage cleanup failure (DUCKDB_DT_TEST_CLEAR_FAIL)";
  return true;
}
#else
void CommitHook() {}
void InjectHook() {}
void ApplyHook() {}
bool ClearHook(std::string &) { return false; }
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
  Require(!s.empty() && s.size() <= 192 && s.find('\0') == std::string::npos,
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
struct DefinedColumn
{
  std::string name, type, charset;
  uint64_t octets = 0, ordinal = 0;
};
struct Definition
{
  std::string type;
  std::vector<DefinedColumn> columns;
  std::vector<std::vector<std::string>> uniques;
  size_t hashes = 0;
  uint64_t changed = 0;
  bool known = true;
  bool looked = false;
};
bool SameBytes(const std::string &charset)
{
  return charset.empty() || charset == "utf8mb4" || charset == "utf8mb3" || charset == "utf8" || charset == "ascii" ||
         charset == "binary";
}
std::string StringMetadata(bool fixed, uint64_t octets)
{
  const auto byte = [](uint64_t value) { return std::string(1, static_cast<char>(value & 255)); };
  return fixed ? byte(254 ^ ((octets & 0x300) >> 4)) + byte(octets) : byte(octets) + byte(octets >> 8);
}
constexpr const char *LOG = "`_duckdb_cdc`.`source_log`";
constexpr const char *CP = "`_duckdb_cdc`.`checkpoints`";
constexpr const char *INTENT = "`_duckdb_cdc`.`ddl_intents`";
constexpr const char *JOURNAL = "`_duckdb_cdc`.`ddl_recovery`";
constexpr const char *KEYS = "`_duckdb_cdc`.`foreign_keys`";

constexpr size_t kDefinitionLimit = 64 * 1024 * 1024;
constexpr const char *SWAP_PENDING = "`_duckdb_cdc`.`rename_pending`";
constexpr const char *SWAP_FINISHED = "`_duckdb_cdc`.`rename_finished`";
constexpr const char *DDL_PROBE = "`_duckdb_cdc`.`ddl_probe`";
constexpr const char *kStatementFormat = "DT2:";
constexpr const char *kSessionMode = "'NO_BACKSLASH_ESCAPES,STRICT_ALL_TABLES,NO_ENGINE_SUBSTITUTION'";
constexpr uint32_t kExplicitTimestamp = 1U << 24;

struct Statement
{
  std::string database, query, time_zone;
  DdlSource source;
  uint32_t timestamp = 0, microseconds = 0;
  bool explicit_timestamp = true;
  std::optional<std::string> charset_collations;

  uint64_t Mode() const
  {
    constexpr uint64_t engine_substitution = uint64_t(1) << 30;
    uint64_t kept = 0;
    for (unsigned bit : {0, 1, 3, 6, 19, 25, 29, 31, 32, 33, 34}) kept |= uint64_t(1) << bit;
    return (source.sql_mode & kept) | kNoBackslashEscapes | engine_substitution;
  }
};

std::vector<std::string> SplitCells(const std::string &text)
{
  std::vector<std::string> out;
  for (size_t at = 0; at < text.size();)
  {
    const size_t colon = text.find(':', at);
    if (colon == std::string::npos || colon - at > 8) throw std::runtime_error("CDC applier: damaged DDL journal");
    const size_t length = std::stoul(text.substr(at, colon - at));
    if (length > text.size() - colon - 1) throw std::runtime_error("CDC applier: damaged DDL journal");
    out.push_back(text.substr(colon + 1, length));
    at = colon + 1 + length;
  }
  return out;
}

void Cell(std::string &out, const std::string &value)
{
  out += std::to_string(value.size()) + ":" + value;
}
std::string TableNames(const std::vector<Effects> &effects, size_t first, size_t last)
{
  std::set<std::string> names;
  for (size_t i = first; i < last; ++i)
    for (const auto &table : effects[i].tables) names.insert(table.database + "." + table.table);
  std::string out;
  size_t listed = 0;
  for (const auto &name : names)
  {
    if (listed++ == 8) return out + ", ...";
    out += (out.empty() ? "" : ", ") + name;
  }
  return out;
}
void AddRows(RowCounts &to, const RowCounts &from)
{
  to.images += from.images;
  to.changes += from.changes;
  to.unknown += from.unknown;
}
}

static std::atomic<bool> native_decode{true};

struct TableKeyLess
{
  bool operator()(const TableKey &a, const TableKey &b) const
  {
    const int database = a.database.compare(b.database);
    return database ? database < 0 : a.table < b.table;
  }
};
static std::atomic<uint64_t> skipped_ddl{0};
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
  std::string tables;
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
  Rows Sql(const std::string &sql, unsigned fields = 0, size_t cell_limit = 1024 * 1024)
  {
    StatementMemory release{mysql};
    Require(sql.size() < packet && sql.size() <= std::numeric_limits<unsigned long>::max(),
            "statement exceeds target max_allowed_packet");
    if (mysql_real_query(mysql, sql.data(), static_cast<unsigned long>(sql.size())))
    {
      const unsigned code = mysql_errno(mysql);
      const std::string error = mysql_error(mysql);
      const std::string message = SqlFailureMessage(code, sql, tables) + FailureCause(error);
      if (IsLockConflict(code) || Passes(error)) throw LockConflict(code, message);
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
        Require(row[i] && lengths[i] <= cell_limit, "invalid metadata value");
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
    Sql("SET SESSION max_statement_time=0");
    Sql("SET SESSION sql_safe_updates=0");
    Sql("SET SESSION completion_type=0");
    Sql("SET SESSION max_join_size=18446744073709551615");
    Sql("SET SESSION sql_big_selects=1");
    Sql("SET SESSION sql_select_limit=18446744073709551615");
    Sql("SET SESSION query_cache_type=OFF");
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
  std::chrono::steady_clock::time_point LastFinished()
  {
    std::lock_guard<std::mutex> guard(mutex_);
    return last_finished_;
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
      const auto finished_at = std::chrono::steady_clock::now();
      const uint64_t busy_us = uint64_t(std::chrono::duration_cast<std::chrono::microseconds>(
          finished_at - started).count());
      const uint64_t cpu_end = ThreadCpuUs();
      if (failure && opened)
      {
        try { link.Sql("ROLLBACK"); } catch (...) {}
      }
      {
        std::lock_guard<std::mutex> guard(mutex_);
        error_ = failure;
        last_busy_us_ = busy_us;
        last_finished_ = finished_at;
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
  std::chrono::steady_clock::time_point last_finished_{};
  bool pending_ = false, stopping_ = false, idle_ = true;
};

std::atomic<const char *> committer_phase{"IDLE"};
std::atomic<uint64_t> committer_batches{0};
std::atomic<uint64_t> committer_target{0};
std::atomic<uint64_t> committer_checkpoint_us_total{0};
std::atomic<uint64_t> committer_commit_us_total{0};
std::atomic<uint64_t> committer_clear_us_total{0};
std::atomic<uint64_t> commit_calls_total{0};
std::atomic<uint64_t> commit_failures_total{0};


constexpr uint64_t kJoinedBytes = 1024 * 1024;

struct Applier::Impl : Link
{
  std::string database, stream, identity, predicate;
  DdlMarkerDirectory ddl_directory;
  Checkpoint checkpoint;
  ApplyTimings timings;
  std::set<std::pair<std::string, std::string>> validated;
  std::map<std::pair<std::string, std::string>, std::vector<uint32_t>> fitted_columns;
  std::map<TableKey, bool, TableKeyLess> checked;
  NativeBatch native;
  SourceQuery source_query;
  std::string log_file;
  uint32_t log_created = 0;
  std::map<TableKey, Definition, TableKeyLess> definitions;
  std::map<TableKey, std::unique_ptr<TableRewrite>, TableKeyLess> rewrites;
  struct Check
  {
    bool done = false;
    uint32_t after = 0;
    std::chrono::steady_clock::time_point retry{};
  };
  std::map<TableKey, Check, TableKeyLess> checks;
  std::set<TableKey, TableKeyLess> verified;
  std::set<std::string> loaded_databases;
  std::map<std::string, TextCoding> codings;
  std::map<unsigned, const TextCoding *> collation_codings;
  std::chrono::steady_clock::time_point ask_source_after{};
  const Definition unreadable = [] { Definition out; out.known = false; return out; }();
  RowShapeCache shapes;
  std::unique_ptr<TableSelection> selection;
  Cascades cascades;
  bool foreign_keys_known = true;
  bool cascades_on = false;
  uint64_t cascades_since = 0;
  SourceTables source_tables;
  bool folded = false, rows_sent = false;
  LockRetry lock_retry;
  bool recovered = false;
  bool failed = false;
  unsigned inject_count = 1;
  bool pipeline = false;
  bool commit_pending = false;
  std::shared_ptr<std::atomic<bool>> commit_done;
  bool accumulate = false;
  uint64_t accumulate_bytes = 0;
  uint64_t generation = 0;
  uint64_t open_first = 0, open_batches = 0, open_bytes = 0;
  uint64_t pending_batches = 0;
  RowCounts inflight_rows, open_rows, pending_rows;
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

  static std::string Lower(std::string name)
  {
    for (char &c : name) if (c >= 'A' && c <= 'Z') c += 'a' - 'A';
    return name;
  }
  Rows Source(const std::string &query, unsigned fields)
  {
    Require(static_cast<bool>(source_query), "the source cannot be queried");
    try
    {
      return source_query(query, fields);
    }
    catch (const SourceSilent &error)
    {
      throw LockConflict(0, error.what());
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
    if (rows.empty()) throw std::runtime_error("DT: the source changes " + db + "." + table + ", which the target does not have");
    if (rows.size() != 1 || !IsDuckdb(rows[0][0]))
      throw std::runtime_error("DT: target table " + db + "." + table + " must use DuckDB");
    if (!primary) return;
    rows = Sql("SELECT COUNT(*) FROM information_schema.STATISTICS WHERE " + filter +
               " AND INDEX_NAME='PRIMARY'", 1);
    if (rows.size() != 1 || !Number(rows[0][0]))
      throw std::runtime_error("DT: target table " + db + "." + table + " requires a primary key; a table without one cannot be "
                               "transferred with this version of the engine");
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
      Require(NameLength(db) != 0, "the source database name must be UTF-8");
      for (unsigned char c : db) Require(c >= 32 && c != 127, "the source database name has a control character");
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
    Sql(std::string("CREATE TABLE IF NOT EXISTS ") + KEYS +
        " (`stream` VARBINARY(255) PRIMARY KEY, `since` BIGINT UNSIGNED NOT NULL,"
        " `read_at` LONGBLOB NOT NULL, `definition` LONGBLOB NOT NULL) ENGINE=DuckDB");
    Validate("_duckdb_cdc", "checkpoints");
    Validate("_duckdb_cdc", "ddl_intents");
    Validate("_duckdb_cdc", "ddl_recovery");
    Sql(std::string("CREATE TABLE IF NOT EXISTS ") + LOG +
        " (`stream` VARBINARY(255) PRIMARY KEY, `file` LONGBLOB NOT NULL, `created` BIGINT UNSIGNED NOT NULL) ENGINE=DuckDB");
    Validate("_duckdb_cdc", "source_log");
    Validate("_duckdb_cdc", "foreign_keys");
    Require(Sql(std::string("SELECT `stream` FROM ") + INTENT + " LIMIT 1", 1).empty(),
            "unresolved DDL intent from legacy format; manual catalog reconciliation required");
    auto rows = Sql(std::string("SELECT `identity`,`source_database`,`sequence`,`file`,`position` FROM ") +
               CP + predicate, 5);
    if (rows.empty())
    {
      Sql(std::string("DELETE FROM ") + KEYS + predicate);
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
    for (const auto &row : Sql(std::string("SELECT `file`,`created` FROM ") + LOG + predicate, 2))
    {
      log_file = row[0];
      log_created = static_cast<uint32_t>(Number(row[1]));
    }
    inject_count = inject_requested;
    pipeline = pipeline_requested;
    staged = checkpoint;
    if (inject_count > 1 || pipeline) ClearStage();
  }
  bool Transferred(const TableKey &table) const
  {
    if (selection) return selection->Matches(table);
    return folded ? Lower(table.database) == Lower(database) : table.database == database;
  }
  void UseForeignKeys(bool enabled, bool fold)
  {
    folded = fold;
    foreign_keys_known = true;
    cascades_on = enabled;
    if (!enabled)
    {
      Sql(std::string("DELETE FROM ") + KEYS + predicate);
      return;
    }
    auto rows = Sql(std::string("SELECT `read_at`,`since`,`definition` FROM ") + KEYS + predicate, 3, kDefinitionLimit);
    foreign_keys_known = !rows.empty();
    if (!foreign_keys_known) return;
    source_tables = SourceTables::Load(rows[0][0], folded);
    cascades = Cascades::Load(rows[0][2], folded, [this](const TableKey &table) { return Transferred(table); });
    cascades_since = Number(rows[0][1]);
  }
  std::vector<TableKey> TransferredTables()
  {
    constexpr size_t page = 2000;
    std::vector<TableKey> tables;
    for (size_t offset = 0;; offset += page)
    {
      auto rows = Sql("SELECT TABLE_SCHEMA,TABLE_NAME FROM information_schema.TABLES WHERE ENGINE='DUCKDB' AND " +
                      (selection ? std::string("TABLE_SCHEMA<>'_duckdb_cdc'") :
                       folded ? "LOWER(TABLE_SCHEMA)=" + Hex(Lower(database)) : "TABLE_SCHEMA=" + Hex(database)) +
                      " ORDER BY TABLE_SCHEMA,TABLE_NAME LIMIT " + std::to_string(page) + " OFFSET " +
                      std::to_string(offset), 2);
      for (auto &row : rows)
      {
        TableKey table{std::move(row[0]), std::move(row[1])};
        if (Transferred(table)) tables.push_back(std::move(table));
      }
      if (rows.size() < page) return tables;
    }
  }
  void SaveForeignKeys()
  {
    Sql(std::string("DELETE FROM ") + KEYS + predicate);
    Sql(std::string("INSERT INTO ") + KEYS + " VALUES (" + Hex(stream) + "," +
        std::to_string(cascades_since) + "," + Hex(source_tables.Store()) + "," + Hex(cascades.Store()) + ")");
  }
  void AdoptForeignKeys(SourceSchema schema)
  {
    if (!schema.denied.empty())
    {
      const auto &table = schema.denied.front();
      throw std::runtime_error("DT foreign keys: the source account cannot see the definition of " + table.database +
                               "." + table.table + ", so cascading foreign keys cannot be checked; run GRANT "
                               "REFERENCES ON `" + table.database + "`.* for this account on the source, with "
                               "sql_log_bin=0 in that session");
    }
    Cascades read(schema.keys, folded, [this](const TableKey &table) { return Transferred(table); });
    auto tables = read.Children();
    for (const auto &parent : read.SelectedParents()) tables.push_back(parent);
    const auto columns = TargetColumns(tables);
    const auto of = [&](const TableKey &table) {
      const auto found = columns.find(Name(table.database, table.table));
      return found == columns.end() ? std::vector<ReferencedColumn>() : found->second;
    };
    std::vector<TableKey> missing;
    for (const auto &child : read.Children())
      if (of(child).empty()) missing.push_back(child);
    if (!missing.empty())
    {
      const auto absent = [&](const TableKey &table) {
        return std::any_of(missing.begin(), missing.end(), [&](const TableKey &other) {
          return other.database == table.database && other.table == table.table;
        });
      };
      schema.keys.erase(std::remove_if(schema.keys.begin(), schema.keys.end(),
                                       [&](const ForeignKey &key) { return absent(key.child); }), schema.keys.end());
      read = Cascades(schema.keys, folded, [this](const TableKey &table) { return Transferred(table); });
    }
    for (const auto &parent : read.SelectedParents())
    {
      const auto described = of(parent);
      if (described.empty())
        throw std::runtime_error("DT foreign keys: " + parent.database + "." + parent.table + " has cascading "
                                 "foreign keys on the source and is missing on the target; take a new snapshot");
      read.Describe(parent, described);
    }
    for (const auto &child : read.Children()) read.CheckCollations(child, of(child));
    cascades = std::move(read);
    source_tables = SourceTables(std::move(schema.start), std::move(schema.position), missing, folded);
    cascades_since = cascades.Empty() ? 0 : checkpoint.sequence;
    source_tables.Check();
    Sql("BEGIN");
    SaveForeignKeys();
    Commit();
    foreign_keys_known = true;
    if (cascades.Empty()) return;
    NoteForeignKeys(std::to_string(cascades.Size()) + " foreign keys with cascades are repeated on the target", false);
    if (cascades_since)
      NoteForeignKeys("this stream already applied changes without repeating cascades; the target may keep rows "
                      "that the source has deleted, take a new snapshot to be sure", true);
  }
  std::pair<std::string, std::string> Name(std::string database, std::string table) const
  {
    if (folded)
      for (auto *name : {&database, &table})
        for (char &c : *name) if (c >= 'A' && c <= 'Z') c += 'a' - 'A';
    return {database, table};
  }
  std::map<std::pair<std::string, std::string>, std::vector<ReferencedColumn>> ReadColumns(const std::string &filter)
  {
    std::map<std::pair<std::string, std::string>, std::vector<ReferencedColumn>> columns;
    const auto query = "SELECT TABLE_SCHEMA,TABLE_NAME,COLUMN_NAME,COLUMN_TYPE," + kTextComparison +
                       " FROM information_schema.COLUMNS WHERE " + filter +
                       " ORDER BY TABLE_SCHEMA,TABLE_NAME,ORDINAL_POSITION LIMIT 2000 OFFSET ";
    for (size_t offset = 0;; offset += 2000)
    {
      const auto rows = Sql(query + std::to_string(offset), 5);
      for (const auto &row : rows)
      {
        auto &table = columns[Name(row[0], row[1])];
        table.push_back({row[2], row[3], row[4], table.size() + 1});
      }
      if (rows.size() < 2000) return columns;
    }
  }
  std::string TargetFilter(const TableKey &table)
  {
    return folded ? "LOWER(TABLE_SCHEMA)=LOWER(" + Hex(table.database) + ") AND LOWER(TABLE_NAME)=LOWER(" +
                    Hex(table.table) + ")" : TableFilter(table.database, table.table);
  }
  std::map<std::pair<std::string, std::string>, std::vector<ReferencedColumn>>
  TargetColumns(const std::vector<TableKey> &tables)
  {
    std::set<std::string> databases;
    for (const auto &table : tables) databases.insert(Name(table.database, table.table).first);
    if (databases.empty()) return {};
    std::string list;
    for (const auto &database : databases) list += (list.empty() ? "" : ",") + Hex(database);
    return ReadColumns(std::string(folded ? "LOWER(TABLE_SCHEMA)" : "TABLE_SCHEMA") + " IN (" + list + ")");
  }
  std::vector<ReferencedColumn> TargetColumns(const TableKey &table)
  {
    return ReadColumns(TargetFilter(table))[Name(table.database, table.table)];
  }
  const Definition &SourceDefinition(const TableKey &table)
  {
    auto known = definitions.find(table);
    if (known == definitions.end())
    {
      if (std::chrono::steady_clock::now() < ask_source_after) return unreadable;
      std::map<TableKey, Definition, TableKeyLess> loaded;
      while (source_query)
      {
        const bool whole = loaded_databases.insert(table.database).second;
        try
        {
          loaded.clear();
          LoadDefinitions(table.database, whole ? std::string() : table.table, loaded);
          break;
        }
        catch (const LockConflict &)
        {
          if (whole) loaded_databases.erase(table.database);
          throw;
        }
        catch (const std::exception &error)
        {
          if (whole) continue;
          WarnSourceDefinition(table.database + "." + table.table, error.what());
          ask_source_after = std::chrono::steady_clock::now() + std::chrono::minutes(1);
          return unreadable;
        }
      }
      loaded[table];
      definitions.merge(loaded);
      known = definitions.find(table);
    }
    auto &out = known->second;
    if (!out.looked)
    {
      if (source_query && (out.columns.empty() || out.columns.back().ordinal != out.columns.size()))
      {
        WarnSourceDefinition(table.database + "." + table.table,
                             "the source does not show all of it to this account, which needs SELECT or REFERENCES on the table");
        out = Definition();
      }
      out.looked = true;
    }
    return out;
  }
  void LoadDefinitions(const std::string &database, const std::string &only,
                       std::map<TableKey, Definition, TableKeyLess> &loaded)
  {
    const auto filter = "TABLE_SCHEMA=" + Hex(database) + (only.empty() ? std::string() : " AND TABLE_NAME=" + Hex(only));
    std::string table, index;
    for (const auto &row : source_query("SELECT TABLE_NAME,1,0,TABLE_TYPE,'',IFNULL(UNIX_TIMESTAMP(CREATE_TIME),0),'' FROM "
                                  "information_schema.TABLES WHERE " + filter +
                                  " UNION ALL SELECT TABLE_NAME,2,ORDINAL_POSITION,COLUMN_NAME,DATA_TYPE,IFNULL(CHARACTER_SET_NAME,''),"
                                  "IFNULL(CHARACTER_OCTET_LENGTH,0) FROM information_schema.COLUMNS WHERE " + filter +
                                  " UNION ALL SELECT TABLE_NAME,3,SEQ_IN_INDEX,INDEX_NAME,COLUMN_NAME,INDEX_TYPE,'' FROM "
                                  "information_schema.STATISTICS WHERE NON_UNIQUE=0 AND " + filter + " ORDER BY 1,2,4,3", 7))
    {
      auto &out = loaded[{database, row[0]}];
      if (row[1] == "1")
      {
        out.type = row[3];
        out.changed = Number(row[5]);
      }
      else if (row[1] == "2") out.columns.push_back({row[3], row[4], row[5], Number(row[6]), Number(row[2])});
      else
      {
        if (out.uniques.empty() || table != row[0] || index != row[3])
        {
          out.uniques.emplace_back();
          out.hashes += row[5] == "HASH";
          table = row[0];
          index = row[3];
        }
        out.uniques.back().push_back(row[4]);
      }
    }
    for (auto &each : loaded)
      std::sort(each.second.columns.begin(), each.second.columns.end(),
                [](const DefinedColumn &a, const DefinedColumn &b) { return a.ordinal < b.ordinal; });
  }
  const TextCoding &Coding(const std::string &charset)
  {
    const auto known = codings.find(charset);
    if (known != codings.end()) return known->second;
    TextCoding coding;
    if (!SameBytes(charset)) coding.convert = Utf8Converter(charset, coding.plain);
    return codings.emplace(charset, std::move(coding)).first->second;
  }
  const TableRewrite *Rewrite(const TableKey &table)
  {
    const auto known = rewrites.find(table);
    if (known != rewrites.end()) return known->second.get();
    const auto &source = SourceDefinition(table);
    if (!source.known) return nullptr;
    auto out = std::make_unique<TableRewrite>();
    const auto target = "information_schema.COLUMNS WHERE " + TargetFilter(table);
    if (source.type == "SEQUENCE")
      out->skip = Sql("SELECT 1 FROM " + target + " LIMIT 1", 1).empty();
    else if (std::any_of(source.columns.begin(), source.columns.end(),
                         [](const DefinedColumn &column) { return !SameBytes(column.charset); }))
    {
      out->columns = source.columns.size();
      out->altered = source.changed;
      size_t place = 0;
      for (const auto &row : Sql("SELECT DATA_TYPE,IFNULL(CHARACTER_SET_NAME,''),IFNULL(CHARACTER_OCTET_LENGTH,0) FROM " +
                                 target + " ORDER BY ORDINAL_POSITION", 3))
      {
        const size_t at = place++;
        if (at >= source.columns.size() || row[1] != "utf8mb4" || row[0] == "enum" || row[0] == "set") continue;
        const auto &from = source.columns[at];
        if (SameBytes(from.charset) || from.type == "enum" || from.type == "set") continue;
        ColumnRewrite column;
        column.longest = Number(row[2]);
        column.defined = Coding(from.charset);
        column.logged = [this](unsigned collation) -> const TextCoding & {
          auto &known = collation_codings[collation];
          if (!known) known = &Coding(CharsetName(collation));
          return *known;
        };
        const std::string lengths = from.type == "tinytext" ? "\x01" : from.type == "text" ? "\x02" :
                                    from.type == "mediumtext" ? "\x03" : from.type == "longtext" ? "\x04" : "";
        column.source_metadata = lengths.empty() ? StringMetadata(from.type == "char", from.octets) : lengths;
        if (row[0] == "varchar" || row[0] == "char")
        {
          const bool fixed = row[0] == "char";
          column.type = fixed ? 254 : 15;
          column.metadata = StringMetadata(fixed, column.longest);
          column.length_bytes = column.longest > 255 ? 2 : 1;
        }
        else
        {
          column.type = 252;
          column.length_bytes = row[0] == "tinytext" ? 1 : row[0] == "text" ? 2 : row[0] == "mediumtext" ? 3 : 4;
          column.metadata = std::string(1, static_cast<char>(column.length_bytes));
        }
        out->changed.emplace(at, std::move(column));
      }
    }
    if (!out->skip && out->changed.empty()) out.reset();
    return rewrites.emplace(table, std::move(out)).first->second.get();
  }
  void RewriteText(Effects &effect, std::vector<ParentChange> *parents = nullptr)
  {
    if (std::none_of(effect.tables.begin(), effect.tables.end(), [&](const TableKey &table) { return Rewrite(table) != nullptr; }))
      return;
    for (auto &statement : effect.statements)
      statement = RewriteRows(statement, effect.format, [this](const TableKey &table) { return Rewrite(table); });
    for (size_t at = effect.statements.size(); at--;)
    {
      if (!effect.statements[at].empty()) continue;
      effect.statements.erase(effect.statements.begin() + static_cast<std::ptrdiff_t>(at));
      if (parents)
        for (auto &change : *parents)
          if (change.statements > at) --change.statements;
    }
    effect.tables.erase(std::remove_if(effect.tables.begin(), effect.tables.end(),
                                       [&](const TableKey &table) { const auto *found = Rewrite(table); return found && found->skip; }),
                        effect.tables.end());
  }
  void CheckCascadeKeys(const std::vector<ParentChange> &changes)
  {
    for (const auto &change : changes)
    {
      const auto *rewrite = Rewrite(change.table);
      if (!rewrite || rewrite->skip) continue;
      for (size_t i = 0; i < change.columns.size(); ++i)
      {
        const auto column = rewrite->changed.find(change.columns[i]);
        if (column == rewrite->changed.end()) continue;
        for (const auto *rows : {&change.before, &change.after})
          for (const auto &row : *rows)
            if (row[i].kind == ParentValue::Text &&
                std::any_of(row[i].bytes.begin(), row[i].bytes.end(), [&](char byte) {
                  const auto code = static_cast<unsigned char>(byte);
                  return code < 0x80 && !column->second.defined.plain[code];
                }))
              throw std::runtime_error("DT foreign keys: a cascade cannot be repeated over the text key of " +
                                       change.table.database + "." + change.table.table + ", whose character set on the "
                                       "source does not contain ASCII; use utf8mb4 there and take a new snapshot");
      }
    }
  }
  void CheckDefinition(const TableKey &table, const std::string &payload, Check &check)
  {
    if (check.done || std::chrono::steady_clock::now() < check.retry) return;
    uint32_t written = 0;
    const auto types = ColumnTypes(payload, table, written);
    if (types.empty() || (check.after && written <= check.after)) return;
    const std::string name = "DT: " + table.database + "." + table.table;
    const auto &source = SourceDefinition(table);
    if (source.type == "SYSTEM VERSIONED")
      throw std::runtime_error(name + " is a table WITH SYSTEM VERSIONING on the source, which is not supported");
    if (std::any_of(types.begin(), types.end(), [](uint8_t type) { return type == 140 || type == 141; }))
      throw std::runtime_error(name + " has a COMPRESSED column on the source, which is not supported");
    const auto target = TargetColumns(table);
    const auto hidden_from = [&](size_t first) {
      return std::all_of(types.begin() + static_cast<std::ptrdiff_t>(first), types.end(), [](uint8_t type) { return type == 8; });
    };
    if (types.size() > target.size() &&
        !(hidden_from(target.size()) && (source.columns.empty() || source.columns.size() == target.size() ||
                                         source.hashes >= types.size() - target.size())))
      throw std::runtime_error(name + " has " + std::to_string(types.size()) + " columns on the source and " +
                               std::to_string(target.size()) + " on the target, so values would be lost; give the target all "
                               "columns of the source and take a new snapshot (a source table WITH SYSTEM VERSIONING has two "
                               "more columns and is not supported)");
    if (source.columns.empty())
    {
      check.done = source.known;
      check.retry = ask_source_after;
      return;
    }
    if (written < source.changed)
    {
      check.after = static_cast<uint32_t>(source.changed - 1);
      return;
    }
    if (types.size() < source.columns.size() || !hidden_from(source.columns.size())) return;
    const auto place = [&](const std::string &column) {
      const auto wanted = FoldName(column);
      size_t at = 0;
      while (at < source.columns.size() && FoldName(source.columns[at].name) != wanted) ++at;
      return at;
    };
    if (written == source.changed && verified.count(Spelled(table)))
    {
      check.after = written;
      return;
    }
    if (written == source.changed &&
        (types.size() != source.columns.size() || target.size() != source.columns.size() ||
         std::any_of(target.begin(), target.end(), [&](const ReferencedColumn &column) {
           return place(column.name) == source.columns.size();
         })))
      return;
    for (size_t i = 0; i < target.size(); ++i)
    {
      const size_t at = place(target[i].name);
      if (at != i && at < source.columns.size() && i < source.columns.size())
        throw std::runtime_error(name + " has its columns in another order on the target than on the source, so values would go "
                                 "to wrong columns; create the table with the order of the source and take a new snapshot");
    }
    std::set<size_t> key;
    for (const auto &row : Sql("SELECT COLUMN_NAME FROM information_schema.STATISTICS WHERE INDEX_NAME='PRIMARY' AND " +
                               TargetFilter(table), 1))
      for (size_t i = 0; i < target.size(); ++i)
        if (FoldName(target[i].name) == FoldName(row[0])) key.insert(i);
    check.done = true;
    if (key.empty() || source.uniques.empty() ||
        std::any_of(source.uniques.begin(), source.uniques.end(), [&](const auto &index) {
          return std::all_of(index.begin(), index.end(), [&](const std::string &column) { return key.count(place(column)) != 0; });
        }))
    {
      verified.insert(Spelled(table));
      return;
    }
    throw std::runtime_error(name + " has a PRIMARY KEY on the target that is not unique on the source, so rows would replace "
                             "each other; create the table with the key of the source and take a new snapshot");
  }
  void ForgetDefinitions()
  {
    definitions.clear();
    rewrites.clear();
    checks.clear();
    loaded_databases.clear();
  }
  void ForgetDefinitions(const std::vector<TableKey> &tables, bool columns_changed)
  {
    if (tables.empty()) return;
    if (folded || std::any_of(tables.begin(), tables.end(), [](const TableKey &table) { return table.table.empty(); }))
    {
      definitions.clear();
      checks.clear();
      loaded_databases.clear();
      if (columns_changed) rewrites.clear();
      return;
    }
    for (const auto &table : tables)
    {
      definitions.erase(table);
      checks.erase(table);
      if (columns_changed) rewrites.erase(table);
    }
  }
  void CheckForeignKeysAt(const DdlPlan &plan, const std::string &payload)
  {
    const TableKey table{plan.database, plan.table};
    if (plan.selected && plan.drops_keys && cascades.ActsOn(table))
      throw std::runtime_error("DT foreign keys: " + plan.database + "." + plan.table + " has a foreign key with CASCADE or "
                               "SET NULL, and the source dropped a key or constraint of this table, which cannot be "
                               "followed; take a new snapshot");
    if (plan.selected && plan.renames_columns && cascades.Involves(table))
      throw std::runtime_error("DT foreign keys: the source renamed a column of " + plan.database + "." + plan.table +
                               ", which a foreign key with CASCADE or SET NULL uses or may use; take a new snapshot");
    if (!cascades.Unsettled(plan) || !(plan.selected || cascades.IsParent(table) || !plan.renames.empty() || !plan.excluded_renames.empty())) return;
    uint32_t domain = 0;
    uint64_t sequence = 0;
    Require(TransactionId(payload, domain, sequence), "DDL without a transaction identifier");
    if (sequence > source_tables.Last(domain)) return;
    throw std::runtime_error("DT foreign keys: " + plan.operation + " of " + plan.database + "." + plan.table +
                             " ran on the source before its foreign keys were read, so cascades before it cannot be "
                             "repeated correctly; take a new snapshot");
  }
  void StoreSourceTables()
  {
    Sql("BEGIN");
    SaveForeignKeys();
    Commit();
  }
  void FollowDdl(const DdlPlan &plan)
  {
    bool changed = source_tables.Follow(plan);
    if (source_tables.Announced())
    {
      source_tables.ReachAnnounced();
      changed = true;
    }
    if (cascades.Empty())
    {
      if (changed) SaveForeignKeys();
      return;
    }
    changed |= cascades.Follow(plan);
    std::vector<TableKey> tables;
    if ((plan.operation == "ALTER" && plan.new_table.empty()) || plan.operation == "CREATE")
      tables.push_back({plan.database, plan.table});
    for (const auto &rename : plan.renames) tables.push_back(rename.second);
    for (const auto &table : tables)
    {
      if (!Transferred(table) || !cascades.IsParent(table)) continue;
      auto columns = TargetColumns(table);
      if (columns.empty() && !plan.renames.empty()) continue;
      cascades.Describe(table, columns);
      changed = true;
    }
    if (changed) SaveForeignKeys();
  }
  void FlushRows()
  {
    if (std::exchange(rows_sent, false)) Sql(std::string("DELETE FROM ") + KEYS + " WHERE `stream`=X''");
  }
  void CheckBinlog(const std::string &bytes)
  {
    Require(packet > 16 && bytes.size() <= ((packet - 16) / 4) * 3,
            "a statement of the source is too big for max_allowed_packet of the target; increase it there and restart the transfer");
  }
  uint64_t Budget() const { return packet > 16 ? ((packet - 16) / 4) * 3 : 0; }
  void CheckStatements(const std::vector<std::string> &statements, const std::string &format,
                       const unsigned char *native_flags = nullptr)
  {
    for (size_t i = 0; i < statements.size(); ++i)
      if ((!native_flags || !native_flags[i]) && statements[i].size() > Budget())
        for (const auto &part : Parts(statements[i], format, Budget())) CheckBinlog(part);
  }
  void Binlog(const std::string &bytes)
  {
    Duration duration{timings.injection_us};
    CheckBinlog(bytes);
    SendBinlog(bytes);
    rows_sent = true;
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
  std::string AnyCaseFilter(const std::string &db, const std::string &table)
  {
    if (!folded) return TableFilter(db, table);
    return "LOWER(TABLE_SCHEMA)=" + Hex(Lower(db)) + " AND LOWER(TABLE_NAME)=" + Hex(Lower(table));
  }
  std::string Snapshot(const std::string &db, const std::string &table)
  {
    if (table.empty()) return {};
    const auto lookup_db = folded ? Lower(db) : db, lookup_table = folded ? Lower(table) : table;
    auto filter = AnyCaseFilter(db, table);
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
    bool old_exists = plan.operation != "DROP" && plan.new_table.empty();
    Require(old_exists == !current.empty(), "DDL table presence mismatch");
    Require(plan.new_table.empty() == current_new.empty(), "DDL destination presence mismatch");
    for (const auto &table : plan.dropped)
      Require(Snapshot(table.database, table.table).empty(), "DDL table presence mismatch");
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
  TableKey Spelled(const TableKey &table) const
  {
    return folded ? TableKey{FoldName(table.database), FoldName(table.table)} : table;
  }
  void FollowVerified(const DdlPlan &plan)
  {
    if (plan.table.empty())
    {
      verified.clear();
      return;
    }
    const auto rename = [&](const TableKey &from, const TableKey &to) {
      const bool known = verified.erase(Spelled(from)) != 0;
      verified.erase(Spelled(to));
      if (known) verified.insert(Spelled(to));
    };
    if (plan.operation == "DROP") verified.erase(Spelled({plan.database, plan.table}));
    for (const auto &table : plan.dropped) verified.erase(Spelled(table));
    for (const auto &pair : plan.renames) rename(pair.first, pair.second);
    if (plan.renames.empty() && !plan.new_table.empty())
      rename({plan.database, plan.table}, {plan.new_database, plan.new_table});
  }
  void FinishDdl(const DdlPlan &plan, const SpoolRecord &record)
  {
    Sql("BEGIN");
    ++position_writes;
    Save(record);
    Sql(std::string("DELETE FROM ") + JOURNAL + predicate);
    FollowDdl(plan);
    Commit();
    checkpoint = {record.sequence, record.source_file, record.source_position};
    staged = checkpoint;
    validated.clear();
    fitted_columns.clear();
    checked.clear();
    std::vector<TableKey> altered{{plan.database, plan.table}};
    if (!plan.new_table.empty()) altered.push_back({plan.new_database, plan.new_table});
    for (const auto &rename : plan.renames) altered.insert(altered.end(), {rename.first, rename.second});
    FollowVerified(plan);
    ForgetDefinitions(altered, true);
    native.Forget();
    ClearMarker();
  }
  std::string MarkerText(const SpoolRecord &record, const std::string &sql,
                         const std::string &before, const std::string &before_new) const
  {
    return DdlMarkerText(identity, stream, record.sequence, record.source_file,
                         record.source_position, sql, before, before_new);
  }
  void ClearMarker()
  {
    if (ddl_directory.fd < 0) return;
    const std::string error = ClearDdlMarker(ddl_directory);
    if (!error.empty()) WarnDdlMarkerClear(error.c_str());
  }
  template <class Step> void InContext(const Statement &statement, const std::string &name, Step &&step)
  {
    const auto microseconds = std::to_string(1000000 + statement.microseconds).substr(1);
    const std::string restore = std::string("SET SESSION sql_mode=") + kSessionMode +
                                ",timestamp=DEFAULT,time_zone=DEFAULT,explicit_defaults_for_timestamp=DEFAULT"
                                ",character_set_collations=DEFAULT";
    Sql("SET SESSION sql_mode=" + std::to_string(statement.Mode()) +
        (statement.timestamp ? ",timestamp=" + std::to_string(statement.timestamp) + "." + microseconds : std::string()) +
        ",explicit_defaults_for_timestamp=" + (statement.explicit_timestamp ? "1" : "0") +
        (statement.time_zone.empty() ? std::string() : ",time_zone=CONVERT(" + Hex(statement.time_zone) + " USING utf8mb4)") +
        (statement.charset_collations ? ",character_set_collations=CONVERT(" + Hex(*statement.charset_collations) +
                                        " USING utf8mb4)" : std::string()));
    tables = name;
    try { step(); }
    catch (...)
    {
      tables.clear();
      try { Sql(restore); } catch (...) {}
      throw;
    }
    tables.clear();
    Sql(restore);
  }
  void RunInContext(const Statement &statement, const std::string &sql, const std::string &name)
  {
    InContext(statement, name, [&] { Sql(sql); });
  }
  void Alter(const DdlPlan &plan, std::string sql)
  {
    try
    {
      Sql(sql);
      return;
    }
    catch (const std::runtime_error &)
    {
      if (mysql_errno(mysql) != ER_TABLE_CANT_HANDLE_AUTO_INCREMENT) throw;
    }
    if (plan.in_place)
    {
      const std::string copy = ", ALGORITHM=COPY";
      if (const auto at = sql.find(copy); at != std::string::npos) sql.erase(at, copy.size());
      try
      {
        Sql(sql);
        return;
      }
      catch (const LockConflict &)
      {
        throw;
      }
      catch (const std::runtime_error &)
      {
      }
    }
    throw std::runtime_error("DT: ALTER of " + plan.database + "." + plan.table + ": the target engine cannot rebuild a "
                             "table with an AUTO_INCREMENT column, which this change needs; upgrade duckdb-engine");
  }
  void ExecuteDdl(const Statement &statement, const DdlPlan &plan, const SpoolRecord &record, const std::string &marker)
  {
    InContext(statement, plan.database + "." + plan.table, [&] { Alter(plan, plan.sql); });
    if (ddl_directory.fd >= 0 && !WriteDdlMarker(ddl_directory, marker))
      WarnDdlMarker(ddl_directory.path.c_str());
    CompleteDdl(plan, record);
  }
  void CompleteDdl(const DdlPlan &plan, const SpoolRecord &record)
  {
    RetryLockConflicts(lock_retry, [&] {
      auto after = Snapshot(plan.database, plan.table);
      auto after_new = Snapshot(plan.new_database, plan.new_table);
      VerifyDdl(plan, after, after_new);
      Sql(std::string("UPDATE ") + JOURNAL + " SET `after_table`=" + Hex(after) +
          ",`after_new`=" + Hex(after_new) + ",`done`=1" + predicate);
      Require(mysql_affected_rows(mysql) == 1, "DDL journal row changed or disappeared");
    });
    FinishDdl(plan, record);
  }
  static std::string Journal(const Statement &statement)
  {
    std::string out = kStatementFormat;
    for (const auto &cell : {std::to_string(statement.source.sql_mode), std::to_string(statement.timestamp),
                             std::to_string(statement.microseconds), std::string(statement.explicit_timestamp ? "1" : "0"),
                             std::string(statement.source.utf8_names ? "1" : "0"), statement.source.database_collation,
                             statement.source.utf8mb4_collation, statement.time_zone,
                             statement.charset_collations ? "=" + *statement.charset_collations : std::string(),
                             statement.database, statement.query})
      Cell(out, cell);
    return out;
  }
  Statement ReadJournal(const std::string &text) const
  {
    Statement out;
    out.source.folded = folded;
    if (text.rfind(kStatementFormat, 0) != 0)
    {
      out.query = text;
      out.database = selection ? std::string() : database;
      out.source.utf8_names = true;
      return out;
    }
    const auto cells = SplitCells(text.substr(std::string(kStatementFormat).size()));
    Require(cells.size() == 11, "damaged DDL journal");
    out.source.sql_mode = Number(cells[0]);
    out.timestamp = static_cast<uint32_t>(Number(cells[1]));
    out.microseconds = static_cast<uint32_t>(Number(cells[2]));
    out.explicit_timestamp = cells[3] == "1";
    out.source.utf8_names = cells[4] == "1";
    out.source.database_collation = cells[5];
    out.source.utf8mb4_collation = cells[6];
    out.time_zone = cells[7];
    if (!cells[8].empty()) out.charset_collations = cells[8].substr(1);
    out.database = cells[9];
    out.query = cells[10];
    return out;
  }
  DdlPlan Plan(const Statement &statement) const
  {
    DdlSource source = statement.source;
    source.explicit_timestamp = statement.explicit_timestamp;
    return selection ? PlanFilteredDdl(statement.query, statement.database, *selection, source) :
                       PlanDdl(statement.query, statement.database, database, source);
  }
  void Collations(Statement &statement, DdlPlan &plan)
  {
    if (plan.needs_database_collation)
    {
      const auto found = Source("SELECT DEFAULT_COLLATION_NAME FROM information_schema.SCHEMATA WHERE " +
                                std::string(folded ? "LOWER(SCHEMA_NAME)=" + Hex(Lower(plan.database)) :
                                                     "SCHEMA_NAME=" + Hex(plan.database)), 1);
      if (found.size() != 1 || found[0][0].empty())
        throw std::runtime_error("DT: the source account does not see the default collation of database " +
                                 plan.database + ", which the new table " + plan.table + " uses; grant it REFERENCES on "
                                 "this database, with sql_log_bin=0 in that session");
      statement.source.database_collation = found[0][0];
    }
    if (plan.needs_utf8mb4_collation)
      statement.source.utf8mb4_collation = Source("SELECT COLLATION(CONVERT(' ' USING utf8mb4))", 1).at(0).at(0);
    if (plan.needs_database_collation || plan.needs_utf8mb4_collation) plan = Plan(statement);
  }
  Rows Offsets(const std::function<Rows(const std::string &, unsigned)> &ask)
  {
    return ask("WITH RECURSIVE a AS (SELECT 0 AS n UNION ALL SELECT n+1 FROM a WHERE n<899), "
               "b AS (SELECT n*4+k AS w FROM a,(SELECT 0 AS k UNION ALL SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT 3) AS part), "
               "c AS (SELECT w,TIMEDIFF(CONVERT_TZ('1970-01-02 00:00:00' + INTERVAL w WEEK,'+00:00','SYSTEM'),"
               "'1970-01-02 00:00:00' + INTERVAL w WEEK) AS o FROM b WHERE w<3500), "
               "d AS (SELECT w,o,LAG(o) OVER (ORDER BY w) AS p FROM c) "
               "SELECT CONCAT(w,' ',o) FROM d WHERE p IS NULL OR p<>o ORDER BY w", 1);
  }
  Rows source_offsets, target_offsets;
  void UseTimeZone(Statement &statement, const DdlPlan &plan, const std::string &before)
  {
    const bool stored = !before.empty() && SplitCells(before).back().find(" timestamp") != std::string::npos;
    if (statement.time_zone.empty() && (plan.times || stored) &&
        (plan.body.find("MODIFY COLUMN ") != std::string::npos || plan.body.find("CHANGE COLUMN ") != std::string::npos))
      statement.time_zone = Source("SELECT @@global.time_zone", 1).at(0).at(0);
    if (statement.time_zone != "SYSTEM") return;
    if (source_offsets.empty())
    {
      source_offsets = Offsets([this](const std::string &query, unsigned fields) { return Source(query, fields); });
      target_offsets = Offsets([this](const std::string &query, unsigned fields) { return Sql(query, fields); });
    }
    if (source_offsets == target_offsets) return;
    if ((plan.times || stored) && source_offsets.size() != 1)
      throw std::runtime_error("DT: " + plan.operation + " of " + plan.database + "." + plan.table + " has or converts "
                               "TIMESTAMP values in the system time zone of the source, and the target has "
                               "another one; start the target in the same time zone");
    const std::string moment = "'1970-01-01 00:00:00' + INTERVAL " + std::to_string(statement.timestamp) + " SECOND";
    statement.time_zone = Source("SELECT TIME_FORMAT(TIMEDIFF(CONVERT_TZ(" + moment + ",'+00:00','SYSTEM')," + moment +
                                 "),'%H:%i')", 1).at(0).at(0);
    if (statement.time_zone.front() != '-') statement.time_zone.insert(0, "+");
  }
  std::string TargetDefinition(const std::string &db, const std::string &table)
  {
    auto found = Sql("SELECT TABLE_SCHEMA,TABLE_NAME FROM information_schema.TABLES WHERE " + AnyCaseFilter(db, table), 2);
    if (found.size() != 1) return {};
    auto definition = Sql("SHOW CREATE TABLE " + Quote(found[0][0]) + "." + Quote(found[0][1]), 2);
    Require(definition.size() == 1, "missing table definition");
    return SchemaDefinition(definition[0][1], found[0][1]);
  }
  bool LooksApplied(const Statement &statement, const DdlPlan &plan, const std::string &before)
  {
    const std::string probe = DDL_PROBE, drop = "DROP TABLE IF EXISTS " + probe, name = plan.database + "." + plan.table;
    const bool create = plan.operation == "CREATE";
    if (!create && before.empty()) return false;
    Sql(drop);
    InContext(statement, name, [&] {
      if (create) Sql("CREATE TABLE " + probe + plan.body);
      else
      {
        Sql("CREATE TABLE " + probe + SplitCells(before).back());
        if (!plan.body.empty()) Alter(plan, "ALTER TABLE " + probe + plan.body);
      }
    });
    const auto expected = TargetDefinition("_duckdb_cdc", "ddl_probe");
    Sql(drop);
    const auto current = plan.new_table.empty() ? TargetDefinition(plan.database, plan.table) :
                                                  TargetDefinition(plan.new_database, plan.new_table);
    if (expected != current) return false;
    return !create || Sql("SELECT 1 FROM " + Quote(plan.database) + "." + Quote(plan.table) + " LIMIT 1", 1).empty();
  }
  void InsertJournal(const std::string &journal, const SpoolRecord &record,
                     const std::string &before, const std::string &before_new)
  {
    Sql(std::string("INSERT INTO ") + JOURNAL + " VALUES (" + Hex(stream) + "," +
        std::to_string(record.sequence) + "," + Hex(record.source_file) + "," +
        std::to_string(record.source_position) + "," + Hex(journal) + "," + Hex(before) +
        "," + Hex(before_new) + ",X'',X'',0)");
  }
  void CompleteSwap(const DdlPlan &plan, const SpoolRecord &record, bool done)
  {
    if (!done) RetryLockConflicts(lock_retry, [&] {
      Sql(std::string("UPDATE ") + JOURNAL + " SET `done`=1" + predicate);
      Require(mysql_affected_rows(mysql) == 1, "DDL journal row changed or disappeared");
    });
    FinishDdl(plan, record);
  }
  void ExecuteSwap(const Statement &statement, const DdlPlan &plan, const SpoolRecord &record)
  {
    RunInContext(statement, plan.sql + ", " + SWAP_PENDING + " TO " + SWAP_FINISHED, plan.database + "." + plan.table);
    CompleteSwap(plan, record, false);
  }
  void Recover()
  {
    auto owners = Sql(std::string("SELECT `stream` FROM ") + JOURNAL, 1);
    Require(owners.empty() || (owners.size() == 1 && owners[0][0] == stream),
            "DDL journal belongs to another stream");
    auto rows = Sql(std::string("SELECT `sequence`,`file`,`position`,`ddl`,`before_table`,"
        "`before_new`,`after_table`,`after_new`,`done` FROM ") + JOURNAL + predicate, 9);
    if (rows.empty())
    {
      ClearMarker();
      return;
    }
    const auto &row = rows.front();
    SpoolRecord record{Number(row[0]), row[1], Number(row[2]), {}};
    Require(checkpoint.sequence != std::numeric_limits<uint64_t>::max() &&
            record.sequence == checkpoint.sequence + 1 && (row[8] == "0" || row[8] == "1"),
            "DDL journal checkpoint mismatch");
    const auto statement = ReadJournal(row[3]);
    auto plan = Plan(statement);
    Require(plan.selected, "DDL journal outside table selection");
    Require(row[3].rfind(kStatementFormat, 0) == 0 || plan.sql == row[3], "noncanonical DDL journal");
    if (plan.renames.size() > 1)
    {
      if (row[8] == "1" || !Snapshot("_duckdb_cdc", "rename_finished").empty()) CompleteSwap(plan, record, row[8] == "1");
      else
      {
        Require(!Snapshot("_duckdb_cdc", "rename_pending").empty(), "ambiguous DDL recovery; manual catalog reconciliation required");
        ExecuteSwap(statement, plan, record);
      }
      return;
    }
    auto marker = MarkerText(record, row[3], row[4], row[5]);
    if (row[8] == "0" && (plan.dropped.size() > 1 || plan.replace))
    {
      if (plan.dropped.size() > 1 && !plan.if_exists) plan.sql.replace(0, 10, "DROP TABLE IF EXISTS");
      ExecuteDdl(statement, plan, record, marker);
      return;
    }
    auto current = Snapshot(plan.database, plan.table);
    auto current_new = Snapshot(plan.new_database, plan.new_table);
    const bool ran = row[8] == "0" && ddl_directory.fd >= 0 &&
                     DdlMarkerMatches(ddl_directory, marker);
    if (row[8] == "0" && !ran && (plan.operation == "CREATE" || plan.operation == "ALTER") &&
        (current != row[4] || current_new != row[5] || plan.renames_columns))
    {
      const bool moved = plan.new_table.empty() ? current != row[4] || plan.renames_columns :
                                                  current.empty() && !current_new.empty();
      if (moved && LooksApplied(statement, plan, row[4]))
      {
        Require(!plan.renames_columns || current != row[4] || !plan.new_table.empty(),
                "ambiguous DDL recovery; manual catalog reconciliation required");
        CompleteDdl(plan, record);
        return;
      }
    }
    auto action = RecoveryAction(plan.operation, row[8] == "1", row[4], row[5],
                                 row[6], row[7], current, current_new, ran);
    if (action == DdlRecoveryAction::Execute) ExecuteDdl(statement, plan, record, marker);
    else if (action == DdlRecoveryAction::Finish) CompleteDdl(plan, record);
    else
    {
      VerifyDdl(plan, current, current_new);
      FinishDdl(plan, record);
    }
  }
  void NoteSkipped(const std::string &what, const SpoolRecord &record, bool changes_queries)
  {
    ++skipped_ddl;
    NoteSkippedDdl(what + " at " + record.source_file + ":" + std::to_string(record.source_position), changes_queries);
  }
  void SkipDdl(const struct SkippedDdl &skipped, const SpoolRecord &record)
  {
    Sql("BEGIN");
    ++position_writes;
    Save(record);
    if (source_tables.Announced())
    {
      source_tables.ReachAnnounced();
      SaveForeignKeys();
    }
    Commit();
    checkpoint = {record.sequence, record.source_file, record.source_position};
    staged = checkpoint;
    validated.clear();
    fitted_columns.clear();
    checked.clear();
    if (skipped.what == "GRANT" || skipped.what == "REVOKE") ForgetDefinitions();
    else ForgetDefinitions(skipped.tables, false);
    NoteSkipped(skipped.what, record, skipped.changes_queries);
  }
  bool Utf8Client(const QueryEvent &ddl)
  {
    if (std::none_of(ddl.query.begin(), ddl.query.end(), [](char c) { return static_cast<unsigned char>(c) >= 0x80; }))
      return false;
    return Sql("SELECT 1 FROM information_schema.COLLATION_CHARACTER_SET_APPLICABILITY "
               "WHERE CHARACTER_SET_NAME IN ('utf8mb3','utf8mb4') AND ID=" + std::to_string(ddl.client_collation), 1).size() == 1;
  }
  void UseCollations(Statement &statement, const std::vector<std::pair<unsigned, unsigned>> &pairs)
  {
    const std::string table = "information_schema.COLLATION_CHARACTER_SET_APPLICABILITY";
    std::string settings;
    statement.source.utf8mb4_collation = "utf8mb4_general_ci";
    for (const auto &[charset, collation] : pairs)
    {
      const auto found = Sql("SELECT a.CHARACTER_SET_NAME,b.FULL_COLLATION_NAME FROM " + table + " a," + table +
                             " b WHERE a.ID=" + std::to_string(charset) + " AND b.ID=" + std::to_string(collation) +
                             " LIMIT 1", 2);
      Require(found.size() == 1, "the target does not know a collation of character_set_collations of the source");
      settings += (settings.empty() ? "" : ",") + found[0][0] + "=" + found[0][1];
      if (found[0][0] == "utf8mb4") statement.source.utf8mb4_collation = found[0][1];
    }
    statement.charset_collations = settings;
  }
  void Ddl(const SpoolRecord &record, const Effects &effects)
  {
    Duration duration{timings.ddl_us};
    const bool utf8 = Utf8Client(effects.ddl);
    if (const auto skipped = myduck::cdc::SkipDdl(effects.ddl.query, effects.ddl.database, utf8, effects.ddl.sql_mode))
    {
      SkipDdl(*skipped, record);
      return;
    }
    Statement statement;
    statement.database = effects.ddl.database;
    statement.query = effects.ddl.query;
    statement.time_zone = effects.ddl.time_zone;
    statement.timestamp = effects.ddl.timestamp;
    statement.microseconds = effects.ddl.microseconds;
    statement.explicit_timestamp = effects.ddl.options & kExplicitTimestamp;
    statement.source.utf8_names = utf8;
    statement.source.folded = folded;
    statement.source.sql_mode = effects.ddl.sql_mode;
    if (effects.ddl.charset_collations) UseCollations(statement, *effects.ddl.charset_collations);
    auto plan = Plan(statement);
    if (plan.operation == "CREATE DATABASE" || plan.operation == "DROP DATABASE")
    {
      if (plan.selected && plan.operation == "DROP DATABASE" &&
          !Sql("SELECT 1 FROM information_schema.TABLES WHERE " +
               std::string(folded ? "LOWER(TABLE_SCHEMA)=" + Hex(Lower(plan.database)) :
                                    "TABLE_SCHEMA=" + Hex(plan.database)) + " LIMIT 1", 1).empty())
        throw std::runtime_error("DT: DROP DATABASE " + plan.database + " removes transferred tables, which is not "
                                 "supported; take a new snapshot");
      if (plan.selected && !plan.sql.empty()) Sql(plan.sql);
      Sql("BEGIN");
      ++position_writes;
      Save(record);
      Commit();
      checkpoint = {record.sequence, record.source_file, record.source_position};
      staged = checkpoint;
      return;
    }
    if (!selection && folded && plan.selected &&
        std::any_of(statement.query.begin(), statement.query.end(), [](char c) { return c >= 'A' && c <= 'Z'; }) &&
        (Lower(plan.table) != plan.table || Lower(plan.database) != plan.database || Lower(plan.new_table) != plan.new_table) &&
        Source("SELECT @@global.lower_case_table_names", 1).at(0).at(0) == "0")
      throw std::runtime_error("DT: " + plan.database + "." + plan.table + " is written with capital letters, the source "
                               "distinguishes letter case and the target does not; take the table names apart or use "
                               "the same lower_case_table_names on both");
    CheckForeignKeysAt(plan, record.payload);
    if (!plan.selected || plan.nothing)
    {
      Sql("BEGIN");
      ++position_writes;
      Save(record);
      FollowDdl(plan);
      Commit();
      checkpoint = {record.sequence, record.source_file, record.source_position};
      staged = checkpoint;
      return;
    }
    Collations(statement, plan);
    const auto name = plan.database + "." + plan.table;
    auto before = Snapshot(plan.database, plan.table);
    auto before_new = Snapshot(plan.new_database, plan.new_table);
    if (plan.operation != "CREATE" && plan.operation != "DROP" && before.empty())
      throw std::runtime_error("DT: the source changes " + name + ", which the target does not have");
    if (plan.renames.size() <= 1 && !before_new.empty())
      throw std::runtime_error("DT: the source renames " + name + " to " + plan.new_database + "." + plan.new_table +
                               ", which the target already has");
    if (!plan.like.table.empty() && Snapshot(plan.like.database, plan.like.table).empty())
      throw std::runtime_error("DT: " + name + " is LIKE " + plan.like.database + "." + plan.like.table +
                               ", which the target does not have");
    UseTimeZone(statement, plan, before);
    ClearMarker();
    if (plan.renames.size() > 1)
    {
      Sql(std::string("DROP TABLE IF EXISTS ") + SWAP_PENDING + ", " + SWAP_FINISHED);
      Sql(std::string("CREATE TABLE ") + SWAP_PENDING + " (`id` INT PRIMARY KEY) ENGINE=DuckDB");
      InsertJournal(Journal(statement), record, {}, {});
      ExecuteSwap(statement, plan, record);
      return;
    }
    const auto journal = Journal(statement);
    InsertJournal(journal, record, before, before_new);
    ExecuteDdl(statement, plan, record, MarkerText(record, journal, before, before_new));
    if (plan.operation == "CREATE" && (before.empty() || plan.replace))
    {
      const auto created = Spelled({plan.database, plan.table});
      if (plan.like.table.empty() || verified.count(Spelled(plan.like))) verified.insert(created);
      else verified.erase(created);
    }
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
  [[noreturn]] static void ThrowCleanup(const std::string &error)
  {
    const std::string message = "CDC applier: stage cleanup failed: " + error;
    if (Passes(error) || error.find("write-write conflict") != std::string::npos) throw LockConflict(0, message);
    throw std::runtime_error(message);
  }
  void ClearStage()
  {
    std::string error;
    if (EngineStage::ClearAll(error)) ThrowCleanup(error);
  }
  void Collect()
  {
    if (!commit_pending) return;
    std::exception_ptr failure;
    {
      Duration duration{timings.wait_committer_us};
      failure = committer->Wait();
    }
    commit_pending = false;
    const bool committed = commit_done && commit_done->load();
    commit_done.reset();
    if (failure && !committed)
    {
      flushes.Fail();
      std::rethrow_exception(failure);
    }
    flushes.Commit(pending_batches);
    Applied(pending_rows);
    checkpoint = pending_checkpoint;
    if (failure) std::rethrow_exception(failure);
  }
  void CollectAfter(const std::exception_ptr &error)
  {
    if (!commit_pending || LockFailure(error)) return;
    try { Collect(); }
    catch (...) {}
  }
  void Launch()
  {
    const uint64_t first = open_first, last = generation;
    const std::string erase = std::string("DELETE FROM ") + CP + predicate;
    const std::string row = PositionRow(open_target);
    const uint64_t batches = open_batches, target = open_target.sequence;
    auto *writes = &position_writes;
    commit_done = std::make_shared<std::atomic<bool>>(false);
    auto done = commit_done;
    auto finish = [erase, row, first, last, batches, target, writes, done](Link &link) {
      struct PhaseReset
      {
        ~PhaseReset() { committer_phase = "IDLE"; }
      } phase_reset;
      committer_batches = batches;
      committer_target = target;
      const auto flush_started = std::chrono::steady_clock::now();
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
        committer_checkpoint_us_total+= UsSince(flush_started);
        uint64_t ignored_first, ignored_last;
        EngineStage::TakeMerge(ignored_first, ignored_last);
        throw;
      }
      committer_checkpoint_us_total+= UsSince(flush_started);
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
      done->store(true);
      commit_calls_total.fetch_add(1, std::memory_order_relaxed);
      committer_commit_us_total+= UsSince(commit_started);
      committer_phase = "CLEARING";
      std::string error;
      const auto clear_started = std::chrono::steady_clock::now();
      bool failed = ClearHook(error) || EngineStage::Clear(first, last, error);
      committer_clear_us_total+= UsSince(clear_started);
      if (failed) ThrowCleanup(error);
    };
    flushes.Submit(open_batches);
    pending_batches = open_batches;
    pending_rows = open_rows;
    open_rows = {};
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
      catch (...) { KeepFailure(failure, std::current_exception()); }
    }
    if (failure) std::rethrow_exception(failure);
  }
  bool InjectBusy()
  {
    for (size_t w = 0; w < inflight_slices.size(); ++w)
      if (workers[w]->Busy()) return true;
    return false;
  }
  void JoinInject()
  {
    inject_pending = false;
    const auto wait_started = std::chrono::steady_clock::now();
    {
      std::exception_ptr failure;
      for (size_t w = 0; w < inflight_slices.size(); ++w) KeepFailure(failure, workers[w]->Wait());
      std::vector<InjectionWorker> measured;
      std::vector<std::chrono::steady_clock::time_point> finished;
      measured.reserve(inflight_slices.size());
      finished.reserve(inflight_slices.size());
      for (size_t w = 0; w < inflight_slices.size(); ++w)
      {
        measured.push_back({workers[w]->LastBusyUs(), workers[w]->LastCpuUs()});
        finished.push_back(workers[w]->LastFinished());
      }
      const auto span = InjectionSpanFromFinish(inflight_submitted, wait_started, finished);
      timings.AddInjection(InjectionFromWorkers(span.wall_us, span.wait_us, measured));
      if (failure) std::rethrow_exception(failure);
    }
    if (!committer) committer = std::make_unique<Worker>();
    if (!open_batches) open_first = inflight_batch;
    ++open_batches;
    open_bytes += inflight_total;
    AddRows(open_rows, inflight_rows);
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
    if (!pipeline) Collect();
  }
  void Applied(const RowCounts &rows)
  {
    timings.row_events+= rows.images;
    timings.row_changes+= rows.changes;
    timings.row_events_unknown+= rows.unknown;
  }
  void ApplyStaged(const std::vector<SpoolRecord> &records, size_t end,
                   std::vector<Effects> &&batch_effects, const RowCounts &rows)
  {
    FinishInject();
    inflight_rows = rows;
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
      const bool checksum = static_cast<unsigned char>(format[format.size() - 5]) == 1;
      bool all = native.Prepare(effects, checksum, inflight_native, reason);
      if (!all && reason == "table id reused for a different table map")
        all = native.Prepare(effects, checksum, inflight_native, reason);
      ++(all ? native_batches : native_fallbacks);
    }
    for (size_t i = 0; i < effects.size(); ++i)
      CheckStatements(effects[i].statements, format, inflight_native.data() + inflight_offsets[i]);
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
          InjectHook();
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
          link.tables = TableNames(effects, slices[w].first, slices[w].second);
          link.SendBinlog(format);
          link.Sql("BEGIN");
          std::string chunk;
          size_t index = 0;
          for (size_t i = slices[w].first; i < slices[w].second; ++i)
            for (const auto &statement : effects[i].statements)
            {
              if (native_flags[index++]) continue;
              const auto add = [&](const std::string &part) {
                if (part.size() > budget - chunk.size())
                {
                  link.SendBinlog(chunk);
                  chunk.clear();
                }
                chunk += part;
              };
              if (statement.size() <= budget) add(statement);
              else for (const auto &part : Parts(statement, format, budget)) add(part);
            }
          if (!chunk.empty()) link.SendBinlog(chunk);
          link.Sql("COMMIT");
        });
    }
    staged = inflight_target;
  }
  void CheckTables(const Effects &effect, const std::string &payload)
  {
    const bool native_on = native_decode.load(std::memory_order_relaxed);
    for (const auto &table : effect.tables)
    {
      auto found = checked.find(table);
      if (found == checked.end())
      {
        auto key = std::make_pair(table.database, table.table);
        if (!validated.count(key))
        {
          Validate(table.database, table.table);
          validated.insert(std::move(key));
        }
        found = checked.emplace(table, false).first;
      }
      CheckDefinition(table, payload, checks[table]);
      if (native_on && !found->second)
      {
        if (!native.Known(table.database, table.table)) DescribeNative(table.database, table.table);
        found->second = true;
      }
    }
  }
  void CheckActive() const
  {
    if (!active()) throw LockConflict(0, "DT: stopped in the middle of a transaction, which is repeated later");
  }
  struct Repeat : Cascades::Target
  {
    Impl &impl;
    explicit Repeat(Impl &owner) : impl(owner) {}
    Rows Read(const std::string &query, unsigned fields) override
    {
      constexpr size_t page = 2000;
      impl.CheckActive();
      impl.FlushRows();
      if (query.size() > 8 && query.compare(query.size() - 8, 8, " LIMIT 1") == 0) return impl.Sql(query, fields);
      std::string order;
      for (unsigned i = 1; i <= fields; ++i) order += (i == 1 ? " ORDER BY " : ",") + std::to_string(i);
      Rows rows;
      for (size_t offset = 0;; offset += page)
      {
        auto part = impl.Sql(query + order + " LIMIT " + std::to_string(page) + " OFFSET " +
                             std::to_string(offset), fields);
        const bool last = part.size() < page;
        std::move(part.begin(), part.end(), std::back_inserter(rows));
        if (last) return rows;
      }
    }
    void Run(const std::string &statement) override
    {
      impl.CheckActive();
      impl.FlushRows();
      impl.Sql(statement);
      impl.rows_sent = true;
    }
  };
  static std::vector<std::string> Parts(const std::string &statement, const std::string &format, uint64_t limit)
  {
    std::vector<std::string> parts;
    StatementSplitter splitter(ChecksumsOn(format), limit,
                               [&](std::string part, bool) { parts.push_back(std::move(part)); });
    for (const auto &event : Events(statement)) splitter.Add(event);
    return parts;
  }
  void RunCascade(std::optional<ParentChange> &pending, std::string &chunk)
  {
    if (!pending) return;
    if (!chunk.empty()) Binlog(chunk);
    chunk.clear();
    Repeat repeat(*this);
    Duration duration{timings.injection_us};
    cascades.Replay(*pending, repeat);
    pending.reset();
  }
  const std::vector<uint32_t> *FittedColumns(const TableKey &table)
  {
    const auto key = std::make_pair(table.database, table.table);
    auto found = fitted_columns.find(key);
    if (found == fitted_columns.end())
    {
      std::vector<uint32_t> fitted;
      for (const auto &row : Sql("SELECT DATA_TYPE,IF(CHARACTER_SET_NAME IN ('utf8mb3','utf8mb4','utf8','ascii'),"
                                 "CHARACTER_OCTET_LENGTH,0),COLUMN_TYPE LIKE '%unsigned%' "
                                 "FROM information_schema.COLUMNS WHERE " + TableFilter(table.database, table.table) +
                                 " ORDER BY ORDINAL_POSITION", 3))
        fitted.push_back(FittedColumn(row[0], Number(row[1]), Number(row[2]) != 0));
      found = fitted_columns.emplace(key, std::move(fitted)).first;
    }
    return &found->second;
  }
  void RunEffect(const Effects &effect, std::vector<ParentChange> &changes, const std::vector<TableKey> &written,
                 std::string &chunk, std::optional<ParentChange> &pending)
  {
    Repeat repeat(*this);
    const uint64_t budget = Budget();
    size_t applied = 0;
    auto change = changes.begin();
    if (pending && cascades.Reaches(pending->table, written)) RunCascade(pending, chunk);
    auto cascade = [&] {
      for (; change != changes.end() && change->statements == applied; ++change)
      {
        const bool joins = !change->update && cascades.OnlyDeletes(change->table) &&
                           !cascades.Reaches(change->table, written);
        if (joins && pending && pending->table.database == change->table.database &&
            pending->table.table == change->table.table && pending->columns == change->columns)
        {
          std::move(change->before.begin(), change->before.end(), std::back_inserter(pending->before));
          continue;
        }
        RunCascade(pending, chunk);
        if (joins)
        {
          pending = std::move(*change);
          continue;
        }
        if (!chunk.empty()) Binlog(chunk);
        chunk.clear();
        Duration duration{timings.injection_us};
        cascades.Replay(*change, repeat);
      }
    };
    const auto add = [&](const std::string &part) {
      if (!chunk.empty() && part.size() > budget - std::min<uint64_t>(budget, chunk.size()))
      {
        Binlog(chunk);
        chunk.clear();
      }
      chunk += part;
    };
    cascade();
    const std::function<const std::vector<uint32_t> *(const TableKey &)> columns =
        [&](const TableKey &table) { return FittedColumns(table); };
    for (const auto &original : effect.statements)
    {
      timings.staged_statement_bytes+= original.size();
      const auto fitted = FitRows(original, effect.format, columns);
      const auto &statement = fitted.empty() ? original : fitted;
      if (statement.size() <= budget) add(statement);
      else for (const auto &part : Parts(statement, effect.format, budget)) add(part);
      ++applied;
      cascade();
    }
    Require(change == changes.end(), "a cascade does not match the row statements");
  }
  void ApplyBig(const SpoolRecord &record, const BigTransaction &big, std::optional<uint32_t> ending,
                bool uncertain_parent)
  {
    constexpr uint64_t part_bytes = 32 << 20;
    Settle();
    if (CompactionRuns()) ClearStage();
    BigTransactionReader file(ddl_directory.fd, big);
    std::string format, identifier, last, chunk;
    for (const auto &event : Events(record.payload))
    {
      const unsigned type = static_cast<unsigned char>(event[4]);
      if (type == 15) format = event;
      else if (type == 162) identifier = event;
      else if (type == 2 || type == 16) last = event;
    }
    const auto upper = [&](std::string_view event) {
      std::string text(QueryText(event, ChecksumsOn(format)));
      for (char &c : text) if (c >= 'a' && c <= 'z') c -= 'a' - 'A';
      return text;
    };
    Require(!format.empty() && !last.empty(), "a big transaction without its end");
    bool rolled_back = false;
    if (static_cast<unsigned char>(last[4]) == 2)
    {
      const auto text = upper(last);
      rolled_back = text == "ROLLBACK";
      Require(rolled_back || text == "COMMIT", "mixed query/row transaction is unsupported");
    }
    bool started = false;
    RowCounts rows;
    std::vector<ParentChange> held;
    std::vector<TableKey> written;
    const auto begin = [&] {
      if (started) return;
      started = true;
      CompactPosition(position_writes);
      Binlog(format);
      Sql("BEGIN");
    };
    StatementSplitter splitter(ChecksumsOn(format), part_bytes, [&](std::string part, bool complete) {
      CheckActive();
      const std::string payload = format + part;
      std::vector<Effects> one;
      one.push_back(DecodeEffects(payload, database, selection.get()));
      auto &effect = one.front();
      RewriteText(effect);
      if (!cascades.Empty())
        for (auto &change : ParentChanges(payload, cascades, selection.get(), uncertain_parent, &written))
          if (cascades.Relevant(change)) held.push_back(std::move(change));
      std::vector<ParentChange> changes;
      if (complete)
      {
        const auto shared = std::make_shared<const std::vector<TableKey>>(std::move(written));
        written.clear();
        changes.swap(held);
        CheckCascadeKeys(changes);
        for (auto &change : changes)
        {
          change.statements = effect.statements.size();
          change.written = shared;
        }
      }
      if (effect.statements.empty() && changes.empty()) return;
      begin();
      AddRows(rows, effect.rows);
      CheckTables(effect, payload);
      tables = TableNames(one, 0, 1);
      std::optional<ParentChange> pending;
      RunEffect(effect, changes, written, chunk, pending);
      RunCascade(pending, chunk);
      if (!chunk.empty()) Binlog(chunk);
      chunk.clear();
      Sql(std::string("DELETE FROM ") + KEYS + " WHERE `stream`=X''");
    });
    std::string_view event;
    while (!rolled_back && file.Next(event))
    {
      const unsigned type = static_cast<unsigned char>(event[4]);
      if (type == 19 || (type >= 23 && type <= 25) || (type >= 30 && type <= 32)) splitter.Add(event);
      else if (type == 2)
      {
        const auto text = upper(event);
        Require(event == last || text == "BEGIN" || text == "COMMIT", "mixed query/row transaction is unsupported");
      }
      else Require(type == 15 || type == 16 || type == 29 || type == 160 || type == 162,
                   "unsupported event in a big transaction");
    }
    begin();
    Save(record);
    if (ending)
    {
      source_tables.Reach(*ending);
      SaveForeignKeys();
    }
    Commit();
    tables.clear();
    Applied(rows);
    checkpoint = {record.sequence, record.source_file, record.source_position};
    staged = checkpoint;
    RemoveBigTransaction(ddl_directory.fd, big.file);
    if (ending) source_tables.Check();
  }
  std::set<std::pair<std::string, std::string>> apart;
  std::function<bool()> active = [] { return true; };
  void RememberLog(const SpoolRecord &record)
  {
    if (record.source_file == log_file || record.payload.size() < 19 || record.payload[4] != 15 ||
        record.payload.size() == EventLength(record.payload.data() + 9)) return;
    const uint32_t created = EventLength(record.payload.data());
    if (!created) return;
    Sql("BEGIN");
    Sql(std::string("DELETE FROM ") + LOG + predicate);
    Sql(std::string("INSERT INTO ") + LOG + " VALUES (" + Hex(stream) + "," + Hex(record.source_file) + "," +
        std::to_string(created) + ")");
    Commit();
    log_file = record.source_file;
    log_created = created;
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
    RememberLog(records[begin]);
    uint64_t next = done;
    std::vector<Effects> effects;
    std::vector<std::vector<ParentChange>> changes;
    std::vector<std::vector<TableKey>> written;
    bool cascading = false;
    uint64_t joined = 0;
    std::set<std::pair<std::string, std::string>> others;
    std::optional<uint32_t> ending;
    std::string format;
    size_t end = begin;
    RowCounts rows;
    for (; end < records.size(); ++end)
    {
      const auto &record = records[end];
      Require(next != std::numeric_limits<uint64_t>::max() && record.sequence == next + 1,
              "nonconsecutive spool sequence");
      Require(record.source_file.size() <= 4096 && record.source_position >= 4,
              "invalid checkpoint coordinates");
      uint32_t domain = 0;
      uint64_t sequence = 0;
      const bool identified = TransactionId(record.payload, domain, sequence);
      if (identified && source_tables.Before(domain, sequence))
      {
        if (end != begin) break;
        Settle();
        source_tables.Reach(domain);
        StoreSourceTables();
        source_tables.Check();
      }
      const bool ends = identified && source_tables.Ends(domain, sequence);
      if (const auto big = FindBigTransaction(record.payload))
      {
        if (end != begin) break;
        ApplyBig(record, *big, ends ? std::optional<uint32_t>(domain) : std::nullopt,
                 source_tables.MayHaveLaterDdl(domain, sequence));
        return end + 1;
      }
      Effects effect;
      std::string without_rolled_back;
      const std::string *payload = &record.payload;
      {
        Duration duration{timings.decode_us};
        if (DropRolledBack(record.payload, without_rolled_back)) payload = &without_rolled_back;
        effect = DecodeEffects(*payload, database, selection.get(), &shapes);
      }
      Require(!selection || effect.transaction_end || *payload == effect.format,
              "incomplete filtered transaction payload");
      Require(!selection || static_cast<unsigned char>(effect.format[effect.format.size() - 5]) == 1,
              "table selection requires CRC32 events");
      if (!effect.ddl.query.empty())
      {
        if (end != begin) break;
        Require(!effect.rollback, "DDL with rollback is unsupported");
        Settle();
        if (ends)
        {
          source_tables.Announce(domain);
          StoreSourceTables();
        }
        Ddl(record, effect);
        checkpoint = {record.sequence, record.source_file, record.source_position};
        staged = checkpoint;
        source_tables.Check();
        return end + 1;
      }
      std::vector<ParentChange> parents;
      std::vector<TableKey> touched;
      if (!cascades.Empty() && !effect.rollback)
      {
        Duration duration{timings.decode_us};
        for (auto &change : ParentChanges(*payload, cascades, selection.get(), source_tables.MayHaveLaterDdl(domain, sequence),
                                          &touched))
          if (cascades.Relevant(change)) parents.push_back(std::move(change));
        CheckCascadeKeys(parents);
      }
      if (!effect.rollback) RewriteText(effect, &parents);
      const bool repeats = !parents.empty();
      if (staging && !effects.empty() && cascading != repeats)
      {
        if (!cascading || std::any_of(effect.tables.begin(), effect.tables.end(), [&](const TableKey &table) {
              return apart.count({table.database, table.table});
            })) break;
        const uint64_t fits = Budget();
        for (const auto &statement : effect.statements) joined += statement.size() > fits ? kJoinedBytes + 1 : statement.size();
        if (joined > kJoinedBytes) break;
        for (const auto &table : effect.tables) others.emplace(table.database, table.table);
      }
      auto key = FormatKey(effect.format);
      if (!effects.empty() && key != format) break;
      if (!effect.rollback) AddRows(rows, effect.rows);
      format = std::move(key);
      cascading |= repeats;
      changes.push_back(std::move(parents));
      written.push_back(std::move(touched));
      CheckTables(effect, *payload);
      effects.push_back(std::move(effect));
      next = record.sequence;
      if (ends)
      {
        ending = domain;
        ++end;
        break;
      }
    }
    if (staging && cascading)
    {
      Settle();
      if (CompactionRuns()) ClearStage();
    }
    else if (staging)
    {
      ApplyStaged(records, end, std::move(effects), rows);
      if (ending)
      {
        Settle();
        source_tables.Reach(*ending);
        StoreSourceTables();
        source_tables.Check();
      }
      return end;
    }
    for (const auto &effect : effects) CheckStatements(effect.statements, effect.format);
    CompactPosition(position_writes);
    tables = TableNames(effects, 0, effects.size());
    Binlog(effects.front().format);
    Sql("BEGIN");
    try
    {
      std::string chunk;
      std::optional<ParentChange> pending;
      for (size_t i = 0; i < effects.size(); ++i) RunEffect(effects[i], changes[i], written[i], chunk, pending);
      RunCascade(pending, chunk);
      if (!chunk.empty()) Binlog(chunk);
    }
    catch (const LockConflict &)
    {
      throw;
    }
    catch (const std::runtime_error &)
    {
      if (others.empty()) throw;
      Sql("ROLLBACK");
      tables.clear();
      apart.insert(others.begin(), others.end());
      return Apply(records);
    }
    Save(records[end - 1]);
    if (ending)
    {
      source_tables.Reach(*ending);
      SaveForeignKeys();
    }
    Commit();
    tables.clear();
    Applied(rows);
    checkpoint = {records[end - 1].sequence, records[end - 1].source_file,
                  records[end - 1].source_position};
    staged = checkpoint;
    if (ending) source_tables.Check();
    return end;
  }
};

Applier::Applier(const std::string &database, const std::string &stream,
                 const std::string &identity, const std::string &initial_file,
                 uint64_t initial_position, const TableSelection *selection,
                 unsigned inject_workers, bool pipeline, LockRetry lock_retry,
                 DdlMarkerDirectory ddl_directory)
    : impl_(std::make_unique<Impl>())
{
  impl_->lock_retry = std::move(lock_retry);
  impl_->ddl_directory = std::move(ddl_directory);
  impl_->Init(database, stream, identity, initial_file, initial_position, selection,
              inject_workers ? inject_workers : 1, pipeline);
}
Applier::~Applier() = default;
void Applier::UseDdlDirectory(DdlMarkerDirectory directory) { impl_->ddl_directory = std::move(directory); }
std::pair<std::string, uint32_t> Applier::SourceLog() const { return {impl_->log_file, impl_->log_created}; }
void Applier::UseForeignKeys(bool enabled, bool folded) { impl_->UseForeignKeys(enabled, folded); }
void Applier::UseSourceQuery(SourceQuery query) { impl_->source_query = std::move(query); }
const char *Applier::CascadeState() const
{
  if (!impl_->cascades_on) return "OFF";
  if (!impl_->foreign_keys_known) return "UNKNOWN";
  if (impl_->cascades_since) return "PARTIAL";
  return impl_->source_tables.Waiting() ? "UNKNOWN" : "COMPLETE";
}
bool Applier::NeedsForeignKeys() const { return !impl_->foreign_keys_known; }
std::vector<TableKey> Applier::TransferredTables() { return impl_->TransferredTables(); }
void Applier::AdoptForeignKeys(SourceSchema schema) { impl_->AdoptForeignKeys(std::move(schema)); }
Checkpoint Applier::Current() { return impl_->checkpoint; }
void Applier::SetNativeDecode(bool enabled) { native_decode.store(enabled); }
uint64_t Applier::SkippedDdl() { return skipped_ddl.load(); }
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
    impl_->CollectAfter(std::current_exception());
    throw;
  }
}
void Applier::Poll()
{
  try { impl_->Poll(); }
  catch (...)
  {
    impl_->failed = true;
    impl_->CollectAfter(std::current_exception());
    throw;
  }
}
void Applier::Quiesce()
{
  try { impl_->Quiesce(); }
  catch (...)
  {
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
    impl_->source_tables.Check();
    impl_->recovered = true;
  }
  catch (...)
  {
    impl_->failed = true;
    mysql_real_query(impl_->mysql, "ROLLBACK", 8);
    throw;
  }
}
void Applier::WhileActive(std::function<bool()> active) { impl_->active = std::move(active); }

size_t Applier::Apply(const std::vector<SpoolRecord> &records)
{
  try
  {
    const size_t applied = impl_->Apply(records);
    ApplyHook();
    return applied;
  }
  catch (...)
  {
    impl_->failed = true;
    impl_->CollectAfter(std::current_exception());
    mysql_real_query(impl_->mysql, "ROLLBACK", 8);
    throw;
  }
}

}
