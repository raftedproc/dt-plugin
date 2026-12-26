#include "applier.h"
#include "big_transaction.h"
#include "ddl.h"
#include "skip_ddl.h"
#include "ddl_recovery.h"
#include "layout.h"
#include "names.h"
#include "events.h"
#include "table_filter.h"
#include "plugin.h"
#include "thd_memory.h"
#include "engine_stage.h"
#include "native_stage.h"

#include <mysql/service_sql.h>

#include <strings.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <cctype>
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
#include <numeric>
#include <set>
#include <stdexcept>
#include <thread>
#include <tuple>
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
constexpr const char *CP = "`_duckdb_cdc`.`checkpoints`";
constexpr const char *INTENT = "`_duckdb_cdc`.`ddl_intents`";
constexpr const char *JOURNAL = "`_duckdb_cdc`.`ddl_recovery`";
constexpr const char *KEYS = "`_duckdb_cdc`.`foreign_keys`";
constexpr const char *LAYOUTS = "`_duckdb_cdc`.`source_columns`";
constexpr const char *LOG = "`_duckdb_cdc`.`source_log`";
constexpr const char *SWAP_PENDING = "rename_pending";
constexpr const char *SWAP_FINISHED = "rename_finished";
constexpr const char *DDL_PROBE = "ddl_probe";

std::string ServiceTable(const char *name) { return std::string("`_duckdb_cdc`.`") + name + "`"; }

constexpr const char *kSessionMode = "'NO_BACKSLASH_ESCAPES,STRICT_ALL_TABLES,NO_ENGINE_SUBSTITUTION'";
constexpr uint64_t kOracleMode = 512;
constexpr uint32_t kExplicitTimestamp = 1U << 24, kIfExists = 1U << 28;

struct Statement
{
  std::string database, query, time_zone;
  DdlCollations collations;
  uint32_t timestamp = 0, microseconds = 0, options = 0;
  bool converts = false, backlog = false, system_time_zone = false;

  uint64_t Mode() const
  {
    constexpr uint64_t engine_substitution = uint64_t(1) << 30;
    constexpr uint64_t strict = uint64_t(3) << 21, zero_dates = uint64_t(3) << 23;
    uint64_t kept = 0;
    for (unsigned bit : {1, 3, 6, 19, 25, 29, 31, 32, 33, 34}) kept |= uint64_t(1) << bit;
    if (converts && !(collations.sql_mode & strict)) kept |= zero_dates;
    return (collations.sql_mode & kept) | kNoBackslashEscapes | engine_substitution;
  }
};
constexpr const char *kStatementFormat = "DT2:";

constexpr size_t kDefinitionLimit = 64 * 1024 * 1024;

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

static const char *Hint(unsigned code)
{
  switch (code)
  {
  case 1032: return ": a row that the source changed is not on the target, because another session changed it there or the "
                    "target was not a copy of the source at the start";
  case 1071: return ": the key is too long for the target, where every letter counts as 4 bytes; use a shorter key on the source, or leave the table out";
  case 1118: return ": the row is too long for the target, where every letter counts as 4 bytes; use TEXT for long columns on the source";
  case 1298: return ": the source ran the statement in a time zone that the target does not know by name; load the time zone tables there "
                    "with mariadb-tzinfo-to-sql, then switch the data transfer OFF and ON";
  case 1173: return ": the table has no PRIMARY KEY; set duckdb_require_primary_key=OFF on the target to allow such tables";
  case 1478: case 1910: return ": the DuckDB engine does not support an option or a column of the table";
  case 4025: return ": a row that the table already had breaks a CHECK or is not valid JSON";
  }
  return "";
}

struct Link
{
  MYSQL *mysql = nullptr;
  bool connected = false;
  bool finds_equal_rows = false;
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
      const std::string message = SqlFailureMessage(code, sql, tables) + Hint(code) + FailureCause(error);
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
    Sql("SET SESSION explicit_defaults_for_timestamp=1");
    Sql(std::string("SET SESSION sql_mode=") + kSessionMode);
    finds_equal_rows =
        !Sql("SELECT 1 FROM information_schema.SYSTEM_VARIABLES WHERE VARIABLE_NAME='DUCKDB_LOCK_WAIT_TIMEOUT'", 1).empty();
    if (finds_equal_rows) Sql("SET SESSION duckdb_lock_wait_timeout=2");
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

struct Applier::Impl : Link
{
  std::string database, stream, identity, predicate;
  DdlMarkerDirectory ddl_directory;
  Checkpoint checkpoint;
  ApplyTimings timings;
  std::set<std::pair<std::string, std::string>> validated;
  std::map<TableKey, bool, TableKeyLess> checked;
  std::map<TableKey, NativeTableMeta, TableKeyLess> described;
  std::map<TableKey, bool, TableKeyLess> keyless;
  bool divides_like_source = false, other_engine = false, uncertain_parent = false;
  uint64_t window_end = 0;
  std::map<TableKey, TemporalPrecisions, TableKeyLess> precisions;
  NativeBatch native;
  RowShapeCache shapes;
  std::unique_ptr<TableSelection> selection;
  Cascades cascades;
  bool foreign_keys_known = true;
  bool cascades_on = false;
  uint64_t cascades_since = 0;
  SourceTables source_tables;
  Layouts layouts;
  bool inside_transaction = false, rows_sent = false;
  bool backlog = false, rewrites_backlog = false;
  std::optional<bool> source_case;
  std::set<TableKey, TableKeyLess> warned_stored;
  std::string log_file;
  uint32_t log_created = 0;
  bool layouts_known = true;
  bool source_state_ready = false;
  std::map<TableKey, std::unique_ptr<TableRewrite>, TableKeyLess> rewrites;
  bool folded = false;
  SourceQuery source_query;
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

  std::string AnyCaseFilter(const std::string &db, const std::string &table)
  {
    if (!folded) return TableFilter(db, table);
    return "LOWER(TABLE_SCHEMA)=" + Hex(FoldName(db)) + " AND LOWER(TABLE_NAME)=" + Hex(FoldName(table));
  }
  std::string TableFilter(const std::string &db, const std::string &table)
  {
    return "TABLE_SCHEMA=" + Hex(db) + " AND TABLE_NAME=" + Hex(table);
  }
  bool Keyless(const TableKey &table)
  {
    const auto known = keyless.find(table);
    if (known != keyless.end()) return known->second;
    const auto filter = TableFilter(table.database, table.table);
    const bool out = Sql("SELECT 1 FROM information_schema.STATISTICS WHERE " + filter + " AND INDEX_NAME='PRIMARY' LIMIT 1", 1).empty();
    keyless.emplace(table, out);
    return out;
  }
  const TemporalPrecisions &Precisions(const TableKey &table)
  {
    const auto known = precisions.find(table);
    if (known != precisions.end()) return known->second;
    auto &out = precisions[table];
    for (const auto &row : Sql("SELECT ORDINAL_POSITION,DATETIME_PRECISION FROM information_schema.COLUMNS WHERE DATETIME_PRECISION IS NOT NULL AND " +
                               TableFilter(table.database, table.table), 2))
      out[Number(row[0]) - 1] = static_cast<unsigned>(Number(row[1]));
    return out;
  }
  Rows Generated(const TableKey &table)
  {
    auto rows = Sql("SELECT COLUMN_NAME,DATA_TYPE,LOWER(IFNULL(GENERATION_EXPRESSION,'')),EXTRA,IFNULL(CHARACTER_SET_NAME,'') FROM "
                    "information_schema.COLUMNS WHERE " + TableFilter(table.database, table.table) + " ORDER BY ORDINAL_POSITION", 5);
    if (std::all_of(rows.begin(), rows.end(), [](const auto &row) { return row[2].empty(); })) return {};
    const auto *layout = layouts.Find(table);
    if (!layout || layout->charsets.empty()) return rows;
    const auto reads_bytes = [](const std::vector<std::string> &row) {
      if (row[1].find("binary") != std::string::npos || row[1].find("blob") != std::string::npos ||
          row[2].find(" charset binary") != std::string::npos) return true;
      for (const std::string name : {"length", "octet_length", "lengthb", "bit_length", "hex", "md5", "sha", "sha1", "sha2", "crc32", "crc32c",
                                     "to_base64", "ord", "ascii", "weight_string", "compress", "password", "old_password", "encode", "encrypt",
                                     "des_encrypt", "aes_encrypt", "kdf"})
        for (size_t at = 0; (at = row[2].find(name + "(", at)) != std::string::npos; ++at)
          if (!at || !(std::isalnum(static_cast<unsigned char>(row[2][at - 1])) || row[2][at - 1] == '_')) return true;
      return false;
    };
    for (const auto &row : rows)
      if (!row[2].empty() && reads_bytes(row))
        for (const auto &column : layout->charsets)
          if (column.second != TableLayout::kOtherLength && row[2].find(Quote(column.first)) != std::string::npos)
            throw std::runtime_error("DT: the generated column " + row[0] + " of " + table.database + "." + table.table + " uses the bytes of " +
                                     column.first + ", which is not UTF-8 on the source, and the target stores it as UTF-8; change " + column.first +
                                     " to utf8mb4 on the source, or leave the table out, and take a new snapshot");
    return rows;
  }
  void CheckGenerated(const TableKey &table)
  {
    const auto rows = Generated(table);
    if (rows.empty()) return;
    std::vector<std::string> dependent{"from_unixtime(", "unix_timestamp("}, modes{"str_to_date("};
    for (const auto &row : rows)
    {
      const auto name = Quote(FoldName(row[0]));
      if (row[1] == "timestamp") dependent.push_back(name);
      if (!row[4].empty())
        for (const char *type : {" as date)", " as datetime", " as time"}) modes.push_back("cast(" + name + type);
    }
    std::vector<std::string> texts;
    for (const auto &row : rows) if (!row[4].empty()) texts.push_back(Quote(FoldName(row[0])));
    const auto temporal = [](const std::string &type) { return type == "date" || type == "datetime" || type == "time"; };
    const auto compared = [&](std::string text) {
      for (const auto &name : texts)
      {
        for (const char *test : {" = ", " <> ", " <=> ", " < ", " > ", " <= ", " >= ", " in (", " not in (", " like ", " not like "})
          for (size_t at; (at = text.find(name + test)) != std::string::npos;) text.erase(at, name.size());
        for (const char *test : {" = ", " <> ", " <=> ", " < ", " > ", " <= ", " >= ", "case "})
          for (size_t at; (at = text.find(test + name)) != std::string::npos;) text.erase(at + std::strlen(test), name.size());
      }
      return text;
    };
    const auto uses = [](std::string text, const std::vector<std::string> &names) {
      for (const auto &name : names)
      {
        for (const char *test : {" is null", " is not null"})
          for (size_t at; (at = text.find(name + test)) != std::string::npos;) text.erase(at, name.size());
        if (text.find(name) != std::string::npos) return true;
      }
      return false;
    };
    std::vector<char> found(rows.size());
    bool divides = false;
    for (bool more = true; more;)
    {
      more = false;
      for (size_t i = 0; i < rows.size(); ++i)
      {
        divides |= Unquoted(rows[i][2]).find(" / ") != std::string::npos;
        const bool mode = uses(rows[i][2], modes) || (temporal(rows[i][1]) && uses(compared(rows[i][2]), texts));
        if (found[i] || rows[i][2].empty() || (!mode && rows[i][1] != "timestamp" && !uses(rows[i][2], dependent))) continue;
        if (rows[i][3].find("STORED") != std::string::npos)
        {
          const bool zone = rows[i][1] == "timestamp" || uses(rows[i][2], dependent);
          const std::string what = "the stored column " + rows[i][0] + " of " + table.database + "." + table.table + " depends on the " +
                                   (mode && zone ? "sql_mode and the time zone" : mode ? "sql_mode" : "time zone") +
                                   " of the session that wrote the row, and the target computes it again";
          auto difference = mode ? ModeDifference() : std::string();
          if (difference.empty() && zone) difference = ZoneDifference();
          if (!difference.empty())
            throw std::runtime_error("DT: " + what + "; " + difference + ", so it would get other values: use the same setting on both servers, "
                                     "make the column VIRTUAL or an ordinary one on the source, or leave the table out, and take a new snapshot");
          if (warned_stored.insert(table).second)
            WarnOnce(what + ": the global settings are the same, but rows of a session that sets another one for itself can get another value there");
        }
        found[i] = more = true;
        dependent.push_back(Quote(FoldName(rows[i][0])));
      }
    }
    if (divides) CheckDivision();
    if (std::none_of(rows.begin(), rows.end(), [&](const auto &row) {
          return row[3].find("STORED") != std::string::npos && temporal(row[1]);
        })) return;
    if (Source("SELECT @@global.sql_mode LIKE '%ALLOW_INVALID_DATES%'", 1).at(0).at(0) == "1")
      throw std::runtime_error("DT: the source allows invalid dates (sql_mode), and " + table.database + "." + table.table + " has a stored column computed "
                               "from a date, which the target would compute in another way; make it VIRTUAL or an ordinary column on the source, or "
                               "leave the table out, and take a new snapshot");
  }
  static std::string Unquoted(const std::string &expression)
  {
    std::string out;
    char quote = 0;
    for (char c : expression)
      if (quote) { if (c == quote) quote = 0; }
      else if (c == '\'' || c == '`') quote = c;
      else out += c;
    return out;
  }
  std::string ZoneDifference()
  {
    const auto source = Source("SELECT @@global.time_zone", 1).at(0).at(0), target = Sql("SELECT @@session.time_zone", 1).at(0).at(0);
    if (source == target && source != "SYSTEM") return {};
    if (Offsets([this](const std::string &query, unsigned fields) { return Source(query, fields); }, source) ==
        Offsets([this](const std::string &query, unsigned fields) { return Sql(query, fields); }, target)) return {};
    return "the global time_zone is " + source + " on the source and " + target + " on the target, and they are not the same time";
  }
  std::string ModeDifference()
  {
    const auto mode = Source("SELECT @@global.sql_mode", 1).at(0).at(0);
    for (const char *flag : {"NO_ZERO_IN_DATE", "NO_ZERO_DATE", "ALLOW_INVALID_DATES"})
      if (mode.find(flag) != std::string::npos) return std::string("the global sql_mode of the source has ") + flag + ", which applying does not use";
    return {};
  }
  void CheckDivision()
  {
    if (std::exchange(divides_like_source, true)) return;
    const auto source = Source("SELECT @@global.div_precision_increment", 1).at(0).at(0),
               target = Sql("SELECT @@session.div_precision_increment", 1).at(0).at(0);
    if (source != target)
      WarnOnce("generated columns with a division can get other digits: the source has div_precision_increment=" + source + " and the target " +
               target + "; set it to " + source + " in the configuration of the target and restart it");
  }
  void RefuseNames(const std::string &query)
  {
    const auto found = Source(query, 2);
    if (!found.empty())
      throw std::runtime_error("DT: the source distinguishes " + found[0][0] + " and " + found[0][1] + ", and the target keeps both under one name "
                               "(lower_case_table_names); use one spelling on the source and take a new snapshot");
  }
  static std::string SpelledLike(const TableKey &table)
  {
    return "BINARY LOWER(TABLE_SCHEMA)=" + Hex(FoldName(table.database)) + " AND BINARY LOWER(TABLE_NAME)=" + Hex(FoldName(table.table));
  }
  bool NamesDiffer()
  {
    if (!folded || selection) return false;
    if (!source_case)
    {
      const bool differ = Source("SELECT @@global.lower_case_table_names", 1).at(0).at(0) == "0";
      if (differ)
      {
        const std::string name = Hex(FoldName(database));
        RefuseNames("SELECT MIN(BINARY SCHEMA_NAME),MAX(BINARY SCHEMA_NAME) FROM information_schema.SCHEMATA WHERE BINARY LOWER(SCHEMA_NAME)=" + name + " HAVING COUNT(*)>1");
        RefuseNames("SELECT MIN(BINARY TABLE_NAME),MAX(BINARY TABLE_NAME) FROM information_schema.TABLES WHERE BINARY LOWER(TABLE_SCHEMA)=" + name +
                    " GROUP BY HEX(LOWER(TABLE_NAME)) HAVING COUNT(*)>1 LIMIT 1");
        WarnOnce("the source distinguishes letter case in names of tables (lower_case_table_names=0) and the target does not; the stream stops if "
                 "two names of the source become one");
      }
      source_case = differ;
    }
    return *source_case;
  }
  void CheckNames(const TableKey &table)
  {
    if (NamesDiffer())
      RefuseNames("SELECT MIN(BINARY TABLE_NAME),MAX(BINARY TABLE_NAME) FROM information_schema.TABLES WHERE " +
                  SpelledLike(table) + " HAVING COUNT(*)>1");
  }
  void CheckNames(const DdlPlan &plan)
  {
    if (!NamesDiffer()) return;
    std::vector<TableKey> names(plan.dropped);
    for (const auto &rename : plan.renames) names.insert(names.end(), {rename.first, rename.second});
    names.push_back({plan.database, plan.table});
    names.push_back({plan.new_database, plan.new_table});
    for (const auto &name : names)
    {
      if (!SameFolded(name.database, database)) continue;
      RefuseNames("SELECT SCHEMA_NAME," + Hex(name.database) + " FROM information_schema.SCHEMATA WHERE BINARY LOWER(SCHEMA_NAME)=" + Hex(FoldName(name.database)) +
                  " AND BINARY SCHEMA_NAME<>" + Hex(name.database) + " LIMIT 1");
      if (!name.table.empty())
        RefuseNames("SELECT TABLE_NAME," + Hex(name.table) + " FROM information_schema.TABLES WHERE " + SpelledLike(name) +
                    " AND BINARY TABLE_NAME<>" + Hex(name.table) + " LIMIT 1");
    }
  }
  bool AnyKeyless(const Effects &effect)
  {
    bool out = false;
    for (const auto &table : effect.tables) out |= Keyless(table);
    return out;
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
    Require(rows.size() == 1 && Number(rows[0][0]) > 0, "target table requires a primary key with this version of the engine");
  }
  Rows Source(const std::string &query, unsigned fields)
  {
    Require(static_cast<bool>(source_query), "the source cannot be queried");
    return source_query(query, fields);
  }
  bool CheckColumns(const TableKey &table, const std::string &payload)
  {
    const auto source = ReadColumns(payload, table);
    const auto &types = source.types;
    if (types.empty()) return true;
    const auto *layout = layouts.Find(table);
    if (layout && layout->versioned) return true;
    const auto filter = TableFilter(table.database, table.table);
    const auto target = Number(Sql("SELECT COUNT(*) FROM information_schema.COLUMNS WHERE " + filter, 1).at(0).at(0));
    constexpr uint8_t hidden_unique_hash = 8, timestamp = 17;
    if (std::any_of(types.begin(), types.end(), [](uint8_t type) { return type == 7 || type == 11 || type == 12; }))
      for (const auto &row : Source("SELECT ORDINAL_POSITION,DATETIME_PRECISION FROM information_schema.COLUMNS WHERE DATETIME_PRECISION IS NOT NULL AND " +
                                    filter, 2))
      {
        const auto &here = Precisions(table);
        const auto found = here.find(Number(row[0]) - 1);
        if (found != here.end() && found->second != Number(row[1]))
          throw std::runtime_error("DT: column " + row[0] + " of " + table.database + "." + table.table + " has " + row[1] + " digits of a second on "
                                   "the source and " + std::to_string(found->second) + " on the target, and the log has the old format of times, "
                                   "which does not say it; use the same type and take a new snapshot");
      }
    const std::string name = "DT: " + table.database + "." + table.table;
    const auto extra = [&](uint8_t type) {
      return types.size() > target && std::all_of(types.begin() + static_cast<std::ptrdiff_t>(target), types.end(),
                                                  [type](uint8_t column) { return column == type; });
    };
    const auto hidden_hashes = [&] {
      const auto now = Source("SELECT (SELECT COUNT(DISTINCT INDEX_NAME) FROM information_schema.STATISTICS WHERE "
                              "INDEX_TYPE='HASH' AND NON_UNIQUE=0 AND INDEX_NAME<>'PRIMARY' AND " + filter +
                              "),(SELECT COUNT(*) FROM information_schema.COLUMNS WHERE " + filter + ")", 2).at(0);
      return Number(now[0]) >= types.size() - target || Number(now[1]) == target;
    };
    if (types.size() != target && !(extra(hidden_unique_hash) && hidden_hashes()))
      throw std::runtime_error(name + " has " + std::to_string(types.size()) + " columns on the source and " +
                               std::to_string(target) + " on the target" +
                               (extra(timestamp) && types.size() == target + 2 ?
                                "; a source table WITH SYSTEM VERSIONING has two more columns, and this one got them before the tables were read; take a new snapshot" :
                                "; take a new snapshot"));
    if (source.period == Period::None && !source.only_deletes) return true;
    const auto found = Source("SELECT TABLE_TYPE FROM information_schema.TABLES WHERE " + filter, 1);
    if (found.empty() ? source.period == Period::Times : found[0][0] == "SYSTEM VERSIONED")
      throw std::runtime_error(name + (found.empty() ? " looks like" : " is") + " a table WITH SYSTEM VERSIONING on the "
                               "source, and it was not when the tables were read; take a new snapshot");
    return !found.empty() || source.period != Period::None;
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
    Validate("_duckdb_cdc", "checkpoints");
    Validate("_duckdb_cdc", "ddl_intents");
    Validate("_duckdb_cdc", "ddl_recovery");
    Require(Sql(std::string("SELECT `stream` FROM ") + INTENT + " LIMIT 1", 1).empty(),
            "unresolved DDL intent from legacy format; manual catalog reconciliation required");
    if (!Sql("SELECT 1 FROM information_schema.TABLES WHERE TABLE_SCHEMA='_duckdb_cdc' AND TABLE_NAME IN "
             "('foreign_keys','source_columns','source_log') LIMIT 1", 1).empty()) PrepareSourceState();
    auto rows = Sql(std::string("SELECT `identity`,`source_database`,`sequence`,`file`,`position` FROM ") +
               CP + predicate, 5);
    if (rows.empty())
    {
      if (source_state_ready)
      {
        Sql(std::string("DELETE FROM ") + KEYS + predicate);
        Sql(std::string("DELETE FROM ") + LAYOUTS + predicate);
        Sql(std::string("DELETE FROM ") + LOG + predicate);
      }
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
    if (source_state_ready)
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
  void PrepareSourceState()
  {
    if (source_state_ready) return;
    Sql(std::string("CREATE TABLE IF NOT EXISTS ") + KEYS +
        " (`stream` VARBINARY(255) PRIMARY KEY, `since` BIGINT UNSIGNED NOT NULL,"
        " `read_at` LONGBLOB NOT NULL, `definition` LONGBLOB NOT NULL) ENGINE=DuckDB");
    Sql(std::string("CREATE TABLE IF NOT EXISTS ") + LAYOUTS +
        " (`stream` VARBINARY(255) PRIMARY KEY, `definition` LONGBLOB NOT NULL) ENGINE=DuckDB");
    Sql(std::string("CREATE TABLE IF NOT EXISTS ") + LOG +
        " (`stream` VARBINARY(255) PRIMARY KEY, `file` LONGBLOB NOT NULL, `created` BIGINT UNSIGNED NOT NULL) ENGINE=DuckDB");
    Validate("_duckdb_cdc", "foreign_keys");
    Validate("_duckdb_cdc", "source_columns");
    Validate("_duckdb_cdc", "source_log");
    source_state_ready = true;
  }
  bool Transferred(const TableKey &table) const
  {
    if (selection) return selection->Matches(table);
    return folded ? SameFolded(table.database, database) : table.database == database;
  }
  void UseForeignKeys(bool enabled, bool fold)
  {
    folded = fold;
    foreign_keys_known = true;
    cascades_on = enabled;
    if (!source_state_ready)
    {
      layouts_known = false;
      layouts = Layouts(folded);
      foreign_keys_known = !enabled;
      return;
    }
    const auto stored = Sql(std::string("SELECT `definition` FROM ") + LAYOUTS + predicate, 1, kDefinitionLimit);
    layouts_known = !stored.empty();
    layouts = layouts_known ? Layouts::Load(stored[0][0], folded) : Layouts(folded);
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
                       folded ? "LOWER(TABLE_SCHEMA)=" + Hex(FoldName(database)) : "TABLE_SCHEMA=" + Hex(database)) +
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
  void SaveSchema(const char *table, const std::string &insert)
  {
    if (insert.size() >= packet)
      throw std::runtime_error("DT: saving schema metadata needs a " + std::to_string(insert.size()) +
                               " byte statement; target max_allowed_packet is " + std::to_string(packet) +
                               " bytes. Increase it above the statement size" +
                               (insert.size() < 128 * 1024 * 1024 ? " (for example, 128M)" : "") +
                               " and restart the transfer");
    Sql(std::string("DELETE FROM ") + table + predicate);
    Sql(insert);
  }
  void SaveForeignKeys()
  {
    SaveSchema(KEYS, std::string("INSERT INTO ") + KEYS + " VALUES (" + Hex(stream) + "," +
               std::to_string(cascades_since) + "," + Hex(source_tables.Store()) + "," + Hex(cascades.Store()) + ")");
  }
  static std::vector<std::string> Described(const SourceSchema::Table &source)
  {
    auto out = source.columns;
    for (const auto &index : source.uniques)
    {
      out.push_back("\n");
      out.insert(out.end(), index.begin(), index.end());
    }
    return out;
  }
  bool SameColumns(const SourceSchema::Table &source)
  {
    const auto columns = TargetColumns(source.name);
    return std::equal(columns.begin(), columns.end(), source.columns.begin(), source.columns.end(),
                      [](const ReferencedColumn &column, const std::string &name) { return SameFolded(column.name, name); });
  }
  std::string Difference(const TableKey &table, std::vector<std::string> wanted)
  {
    for (auto &name : wanted) name = FoldName(name);
    if (wanted.empty()) return {};
    const auto indexes = std::find(wanted.begin(), wanted.end(), "\n");
    std::vector<std::string> names;
    for (const auto &column : TargetColumns(table)) names.push_back(FoldName(column.name));
    if (!std::equal(names.begin(), names.end(), wanted.begin(), indexes) &&
        std::is_permutation(names.begin(), names.end(), wanted.begin(), indexes))
      return "the columns of " + table.database + "." + table.table + " have another order on the target than on the source, so "
             "values would go to wrong columns; create the table with the order of the source and take a new snapshot";
    std::set<std::string> key;
    for (const auto &row : Sql("SELECT COLUMN_NAME FROM information_schema.STATISTICS WHERE INDEX_NAME='PRIMARY' AND " +
                               AnyCaseFilter(table.database, table.table), 1)) key.insert(FoldName(row[0]));
    if (key.empty()) return {};
    for (auto index = indexes; index != wanted.end();)
    {
      const auto next = std::find(index + 1, wanted.end(), "\n");
      if (std::all_of(index + 1, next, [&](const std::string &name) { return key.count(name) != 0; })) return {};
      index = next;
    }
    return "the PRIMARY KEY of " + table.database + "." + table.table + " on the target is not unique on the source, so rows would "
           "replace each other; create the table with the key of the source, or without one if it has none, and take a new snapshot";
  }
  void CheckSourceTables()
  {
    source_tables.Check();
    if (source_tables.Expected().empty()) return;
    for (const auto &source : source_tables.Expected())
      if (const auto difference = Difference(source.first, source.second); !difference.empty()) throw std::runtime_error("DT: " + difference);
    source_tables.ForgetExpected();
    StoreSourceTables();
  }
  void SaveLayouts()
  {
    SaveSchema(LAYOUTS, std::string("INSERT INTO ") + LAYOUTS + " VALUES (" + Hex(stream) + "," +
               Hex(layouts.Store()) + ")");
  }
  void SaveLog(const std::string &file, uint32_t created)
  {
    Sql(std::string("DELETE FROM ") + LOG + predicate);
    Sql(std::string("INSERT INTO ") + LOG + " VALUES (" + Hex(stream) + "," + Hex(file) + "," + std::to_string(created) + ")");
  }
  void AdoptSource(SourceSchema schema, const std::pair<std::string, uint32_t> &log)
  {
    PrepareSourceState();
    if (!layouts_known)
    {
      if (!cascades_on)
        for (const auto &source : schema.columns)
        {
          const auto difference = Difference(source.name, Described(source));
          if (schema.start != schema.position && (!difference.empty() || !SameColumns(source))) layouts.Expect({source.name, Described(source)});
          else if (!difference.empty()) throw std::runtime_error("DT: " + difference);
        }
      for (const auto &source : schema.columns)
      {
        TableLayout layout;
        layout.collation = source.collation;
        for (size_t i = 0; i < source.columns.size(); ++i) layout.charsets[FoldName(source.columns[i])] = source.charsets[i];
        if (!source.definition.empty())
        {
          Statement created;
          created.database = source.name.database;
          created.query = source.definition;
          for (const char *mark : {"/*!50100 ", "/*!50500 ", "/*M!100301 ", "*/"})
            for (size_t at; (at = created.query.find(mark)) != std::string::npos;) created.query.erase(at, std::strlen(mark));
          created.collations.sql_mode = 0;
          created.collations.utf8_names = true;
          try
          {
            const auto plan = Plan(created);
            layout.partitions = plan.partitions;
            layout.versioned = plan.versioning > 0;
            layout.row_end = plan.row_end;
            for (const auto &name : plan.compressed) layout.compressed.insert(FoldName(name));
          }
          catch (const VersionsByTransaction &) { throw; }
          catch (const std::runtime_error &) { layout.partitions.method = "OTHER"; }
        }
        layouts.Set(source.name, std::move(layout));
      }
      for (const auto &sequence : schema.sequences) if (Transferred(sequence)) layouts.AddSequence(sequence);
      for (const auto &source : schema.databases) layouts.SetDatabase(source.first, source.second);
      layouts.ReadAt(schema.position);
    }
    if (!foreign_keys_known)
    {
      AdoptForeignKeys(std::move(schema), log);
      return;
    }
    Sql("BEGIN");
    SaveLayouts();
    Commit();
    layouts_known = true;
  }
  void AdoptForeignKeys(SourceSchema schema, const std::pair<std::string, uint32_t> &log)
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
    std::vector<TableKey> missing;
    for (const auto &child : read.Children())
      if (Snapshot(child.database, child.table).empty()) missing.push_back(child);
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
      if (Snapshot(parent.database, parent.table).empty())
        throw std::runtime_error("DT foreign keys: " + parent.database + "." + parent.table + " has cascading "
                                 "foreign keys on the source and is missing on the target; take a new snapshot");
      read.Describe(parent, TargetColumns(parent));
    }
    for (const auto &child : read.Children()) read.CheckCollations(child, TargetColumns(child));
    cascades = std::move(read);
    source_tables = SourceTables(std::move(schema.start), std::move(schema.position), missing, folded);
    for (auto &source : schema.columns)
      if (!SameColumns(source) || !Difference(source.name, Described(source)).empty()) source_tables.Expect({source.name, Described(source)});
    cascades_since = cascades.Empty() ? 0 : checkpoint.sequence;
    CheckSourceTables();
    Sql("BEGIN");
    if (!layouts_known) SaveLayouts();
    SaveForeignKeys();
    const bool first_log = log_file.empty() && log.second;
    if (first_log) SaveLog(log.first, log.second);
    Commit();
    if (first_log) std::tie(log_file, log_created) = log;
    layouts_known = foreign_keys_known = true;
    if (cascades.Empty()) return;
    NoteForeignKeys(std::to_string(cascades.Size()) + " foreign keys with cascades are repeated on the target", false);
    if (cascades_since)
      NoteForeignKeys("this stream already applied changes without repeating cascades; the target may keep rows "
                      "that the source has deleted, take a new snapshot to be sure", true);
  }
  std::vector<ReferencedColumn> TargetColumns(const TableKey &table)
  {
    auto filter = AnyCaseFilter(table.database, table.table);
    std::vector<ReferencedColumn> columns;
    for (auto &row : Sql("SELECT COLUMN_NAME,COLUMN_TYPE," + kTextComparison + " FROM "
                         "information_schema.COLUMNS WHERE " + filter + " ORDER BY ORDINAL_POSITION", 3))
      columns.push_back({row[0], row[1], row[2], columns.size() + 1});
    return columns;
  }
  void CheckForeignKeysAt(const DdlPlan &plan, const std::string &payload)
  {
    if (!cascades_on || !cascades.Unsettled(plan) || !(plan.selected || cascades.IsParent({plan.database, plan.table}) ||
                                                       !plan.renames.empty() || !plan.dropped.empty())) return;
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
  std::vector<ReferencedColumn> SourceColumns(const TableKey &table)
  {
    std::vector<ReferencedColumn> columns;
    for (auto &row : Source("SELECT COLUMN_NAME,COLUMN_TYPE," + kTextComparison + " FROM information_schema.COLUMNS WHERE " +
                            AnyCaseFilter(table.database, table.table) + " ORDER BY ORDINAL_POSITION", 3))
      columns.push_back({row[0], row[1], row[2], columns.size() + 1});
    return columns;
  }
  ForeignKey NewForeignKey(const DdlPlan &plan, const DdlForeignKey &defined)
  {
    ForeignKey key;
    key.child = plan.new_table.empty() ? TableKey{plan.database, plan.table} : TableKey{plan.new_database, plan.new_table};
    key.parent = defined.parent;
    const auto same = [&](const TableKey &a, const TableKey &b) {
      return folded ? FoldName(a.database) == FoldName(b.database) && FoldName(a.table) == FoldName(b.table) :
                      a.database == b.database && a.table == b.table;
    };
    if (same(key.parent, {plan.database, plan.table})) key.parent = key.child;
    key.name = defined.name;
    key.on_delete = defined.on_delete;
    key.on_update = defined.on_update;
    key.columns = defined.columns;
    const std::string name = key.parent.database + "." + key.parent.table;
    std::vector<ReferencedColumn> columns;
    if (Transferred(key.parent)) columns = TargetColumns(key.parent);
    else
    {
      columns = SourceColumns(key.parent);
      if (columns.empty() ||
          !Source("SELECT 1 FROM information_schema.REFERENTIAL_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=" + Hex(key.parent.database) +
                  " AND TABLE_NAME=" + Hex(key.parent.table) + " AND (DELETE_RULE IN ('CASCADE','SET NULL') OR "
                  "UPDATE_RULE IN ('CASCADE','SET NULL')) LIMIT 1", 1).empty())
        throw std::runtime_error("DT foreign keys: " + key.child.database + "." + key.child.table + " got a cascading foreign "
                                 "key to " + name + ", which is not transferred and " +
                                 (columns.empty() ? "is not visible to the source account" : "has cascading foreign keys itself") +
                                 "; take a new snapshot");
    }
    key.parent_columns = columns.size();
    for (const auto &referenced : defined.referenced)
    {
      const auto found = std::find_if(columns.begin(), columns.end(), [&](const ReferencedColumn &column) {
        return FoldName(column.name) == FoldName(referenced);
      });
      if (found != columns.end()) key.referenced.push_back(*found);
      else if (columns.empty()) key.referenced.push_back({referenced, {}, {}, 0});
      else throw std::runtime_error("DT foreign keys: " + name + " does not have the referenced column " + referenced);
    }
    return key;
  }
  void NameForeignKeys(const TableKey &child)
  {
    std::map<std::string, std::vector<std::vector<std::string>>> found;
    bool asked = false;
    cascades.NameKeys(child, [&](const ForeignKey &key) {
      if (!asked)
        for (auto &row : Source("SELECT CONSTRAINT_NAME,COLUMN_NAME,REFERENCED_TABLE_SCHEMA,REFERENCED_TABLE_NAME,"
                                "REFERENCED_COLUMN_NAME FROM information_schema.KEY_COLUMN_USAGE WHERE REFERENCED_TABLE_NAME "
                                "IS NOT NULL AND " + AnyCaseFilter(child.database, child.table) +
                                " ORDER BY CONSTRAINT_NAME,ORDINAL_POSITION", 5))
          found[row[0]].push_back({FoldName(row[1]), FoldName(row[2]), FoldName(row[3]), FoldName(row[4])});
      asked = true;
      std::vector<std::vector<std::string>> wanted;
      for (size_t i = 0; i < key.columns.size(); ++i)
        wanted.push_back({FoldName(key.columns[i]), FoldName(key.parent.database), FoldName(key.parent.table), FoldName(key.referenced[i].name)});
      std::string name;
      for (const auto &candidate : found)
        if (candidate.second == wanted)
        {
          if (!name.empty()) return std::string();
          name = candidate.first;
        }
      return GeneratedName(name) ? name : std::string();
    });
  }
  std::vector<std::string> TextColumns(const TableKey &table)
  {
    std::vector<std::string> names;
    for (const auto &row : Sql("SELECT COLUMN_NAME FROM information_schema.COLUMNS WHERE CHARACTER_SET_NAME IS NOT NULL AND "
                               "DATA_TYPE NOT IN ('enum','set') AND " + AnyCaseFilter(table.database, table.table), 1))
      names.push_back(row[0]);
    return names;
  }
  const TableRewrite *Rewrite(const TableKey &table)
  {
    const auto known = rewrites.find(table);
    if (known != rewrites.end()) return known->second.get();
    auto &rewrite = rewrites[table];
    if (!layouts.IsSequence(table) && source_query &&
        Sql("SELECT 1 FROM information_schema.TABLES WHERE " + TableFilter(table.database, table.table), 1).empty())
    {
      const auto type = Source("SELECT TABLE_TYPE FROM information_schema.TABLES WHERE " + TableFilter(table.database, table.table), 1);
      if (type.size() == 1 && type[0][0] == "SEQUENCE")
      {
        layouts.AddSequence(table);
        if (!inside_transaction) Sql("BEGIN");
        SaveLayouts();
        if (!inside_transaction) Commit();
      }
    }
    if (layouts.IsSequence(table))
    {
      rewrite = std::make_unique<TableRewrite>();
      rewrite->skip = true;
      return rewrite.get();
    }
    const auto *layout = layouts.Find(table);
    const bool doubted = backlog;
    if (!doubted && (!layout || (layout->charsets.empty() && !layout->versioned && layout->compressed.empty()))) return nullptr;
    static const TableLayout ordinary;
    if (!layout) layout = &ordinary;
    auto out = std::make_unique<TableRewrite>();
    out->hidden_period = layout->versioned && layout->row_end.empty();
    for (const auto &row : Sql("SELECT COLUMN_NAME,DATA_TYPE,IFNULL(CHARACTER_OCTET_LENGTH,0),IFNULL(CHARACTER_SET_NAME,'') FROM information_schema.COLUMNS WHERE " +
                               TableFilter(table.database, table.table) + " ORDER BY ORDINAL_POSITION", 4))
    {
      const size_t place = out->columns++;
      const auto charset = layout->charsets.find(FoldName(row[0]));
      if (layout->versioned && !layout->row_end.empty() && SameFolded(row[0], layout->row_end)) out->row_end = place;
      const bool compressed = layout->compressed.count(FoldName(row[0])) != 0, text = charset != layout->charsets.end();
      const bool checked = doubted && !compressed && !row[3].empty() && row[1] != "enum" && row[1] != "set";
      if (!text && !compressed && !checked) continue;
      ColumnRewrite column;
      if (text && charset->second != TableLayout::kOtherLength) column.convert = Utf8Converter(charset->second);
      else if (text || checked) column.convert = [](std::string_view value) { return std::string(value); };
      if (checked)
      {
        const bool other = text && charset->second != TableLayout::kOtherLength;
        if (!other || layouts.Guessed(table))
        {
          column.check = [other, name = table.database + "." + table.table](std::string_view value) {
            if (!other && Plain(value)) return;
            const std::string checked_text(value);
            if ((!Ascii(checked_text) && (NameLength(checked_text, true) != 0) == other) || (!other && TwoBytes(checked_text)))
              throw std::runtime_error("DT: a text of " + name + " is not in the character set that the table had when the tables of "
                                       "the source were read; it was changed after the snapshot and before the first start, take a new snapshot");
          };
          column.convert = [then = column.convert, check = column.check](std::string_view value) {
            check(value);
            return then(value);
          };
          if (other) column.check = nullptr;
        }
      }
      if (compressed)
        column.convert = [then = column.convert](std::string_view value) {
          auto plain = Uncompressed(value);
          return then ? then(plain) : plain;
        };
      column.longest = Number(row[2]);
      const auto bytes = [](uint64_t value) { return std::string(1, static_cast<char>(value & 255)); };
      const auto &type = row[1];
      if (type == "varchar" || type == "char" || type == "varbinary")
      {
        const bool fixed = type == "char";
        column.type = fixed ? 254 : 15;
        column.metadata = fixed ? bytes(254 ^ ((column.longest & 0x300) >> 4)) + bytes(column.longest) :
                                  bytes(column.longest) + bytes(column.longest >> 8);
        column.length_bytes = column.longest > 255 ? 2 : 1;
      }
      else if (type.size() >= 4 && (type.compare(type.size() - 4, 4, "text") == 0 || type.compare(type.size() - 4, 4, "blob") == 0))
      {
        column.type = 252;
        column.length_bytes = type[0] == 't' && type[1] == 'i' ? 1 : type.size() == 4 ? 2 : type[0] == 'm' ? 3 : 4;
        column.metadata = bytes(column.length_bytes);
      }
      else
        throw std::runtime_error("DT: column " + row[0] + " of " + table.database + "." + table.table + " is " +
                                 (text ? charset->second : std::string("compressed")) + " text on the source and " + type + " on the target; make it a text "
                                 "column there or take a new snapshot");
      out->changed.emplace(place, std::move(column));
    }
    if (!out->columns) return nullptr;
    out->precisions = Precisions(table);
    out->only_checks = !layout->versioned && std::all_of(out->changed.begin(), out->changed.end(), [](const auto &column) {
      return column.second.check != nullptr;
    });
    if (layout->versioned && !out->hidden_period && out->row_end == TableRewrite::kNone)
      throw std::runtime_error("DT: " + table.database + "." + table.table + " does not have the column " + layout->row_end +
                               " of the source on the target; take a new snapshot");
    rewrite = std::move(out);
    return rewrite.get();
  }
  void RewriteText(Effects &effect)
  {
    if (rewrites_backlog != backlog) rewrites.clear();
    rewrites_backlog = backlog;
    std::vector<std::pair<const TableKey *, const TableRewrite *>> wanted;
    for (const auto &table : effect.tables)
      if (const auto *rewrite = Rewrite(table)) wanted.emplace_back(&table, rewrite);
    if (wanted.empty()) return;
    const std::function<const TableRewrite *(const TableKey &)> find = [&](const TableKey &table) {
      for (const auto &known : wanted)
        if (known.first->table == table.table && known.first->database == table.database) return known.second;
      return Rewrite(table);
    };
    for (auto &statement : effect.statements)
      if (!RowsUnchanged(statement, effect.format, find)) statement = RewriteRows(statement, effect.format, find);
    effect.tables.erase(std::remove_if(effect.tables.begin(), effect.tables.end(),
                                       [&](const TableKey &table) { return layouts.IsSequence(table); }), effect.tables.end());
  }
  bool KeepsForeignKeys(const DdlPlan &plan)
  {
    if (plan.engine_named) return !plan.engine_without_keys;
    const auto &table = plan.new_table.empty() ? TableKey{plan.database, plan.table} : TableKey{plan.new_database, plan.new_table};
    const auto found = Source("SELECT IFNULL(ENGINE,''),IFNULL(UNIX_TIMESTAMP(CREATE_TIME),0)<=" + std::to_string(uint64_t(plan.timestamp) + 1) +
                              ",EXISTS(SELECT 1 FROM information_schema.REFERENTIAL_CONSTRAINTS r WHERE r.CONSTRAINT_SCHEMA=t.TABLE_SCHEMA AND "
                              "r.TABLE_NAME=t.TABLE_NAME) FROM information_schema.TABLES t WHERE " + AnyCaseFilter(table.database, table.table), 3);
    if (!found.empty() && SameFolded(found[0][0], "InnoDB") && found[0][2] == "1") return true;
    if (!found.empty() && !SameFolded(found[0][0], "InnoDB") && found[0][1] == "1") return false;
    if (SameFolded(Source("SELECT @@global.default_storage_engine", 1).at(0).at(0), "InnoDB")) return true;
    throw std::runtime_error("DT foreign keys: " + plan.operation + " of " + table.database + "." + table.table + " defines a foreign key and names no "
                             "engine, the table was changed since, and the source uses another default engine than InnoDB, so it is not known if the "
                             "key is followed; take a new snapshot");
  }
  bool KeyExists(const DdlPlan &plan, const DdlForeignKey &wanted)
  {
    const TableKey table{plan.database, plan.table};
    if (!wanted.unless_exists || wanted.name.empty()) return false;
    if (cascades.Named(table, wanted.name)) return true;
    std::vector<std::string> columns;
    for (const auto &row : Source("SELECT k.COLUMN_NAME,k.REFERENCED_TABLE_SCHEMA,k.REFERENCED_TABLE_NAME,k.REFERENCED_COLUMN_NAME,r.DELETE_RULE,"
                                  "r.UPDATE_RULE FROM information_schema.KEY_COLUMN_USAGE k JOIN information_schema.REFERENTIAL_CONSTRAINTS r ON "
                                  "r.CONSTRAINT_SCHEMA=k.TABLE_SCHEMA AND r.TABLE_NAME=k.TABLE_NAME AND r.CONSTRAINT_NAME=k.CONSTRAINT_NAME WHERE "
                                  "k.TABLE_SCHEMA=" + Hex(table.database) + " AND k.TABLE_NAME=" + Hex(table.table) + " AND LOWER(k.CONSTRAINT_NAME)=" +
                                  Hex(FoldName(wanted.name)) + " ORDER BY k.ORDINAL_POSITION", 6))
    {
      const size_t at = columns.size();
      const auto rule = [](const std::string &text) { return text.empty() || text == "NO ACTION" ? std::string("RESTRICT") : text; };
      if (at >= wanted.columns.size() || !SameFolded(row[0], wanted.columns[at]) || !SameFolded(row[1], wanted.parent.database) ||
          !SameFolded(row[2], wanted.parent.table) || !SameFolded(row[3], wanted.referenced[at]) || rule(row[4]) != rule(wanted.on_delete) ||
          rule(row[5]) != rule(wanted.on_update))
        throw std::runtime_error("DT foreign keys: " + table.database + "." + table.table + " has a foreign key " + wanted.name + " on the source that "
                                 "differs from the one in ADD ... IF NOT EXISTS, and it is not known if it was there before; take a new snapshot");
      columns.push_back(row[0]);
    }
    return false;
  }
  void FollowDdl(const DdlPlan &plan)
  {
    if (layouts.Follow(plan, plan.existed, [this](const TableKey &table) { return TextColumns(table); })) SaveLayouts();
    bool changed = source_tables.Follow(plan);
    if (source_tables.Announced())
    {
      source_tables.ReachAnnounced();
      changed = true;
    }
    std::vector<ForeignKey> added;
    const auto acts = [](const DdlForeignKey &key) { return Cascades::Acts(key.on_delete) || Cascades::Acts(key.on_update); };
    if (cascades_on && plan.selected && std::any_of(plan.add_keys.begin(), plan.add_keys.end(), acts) && KeepsForeignKeys(plan))
      for (const auto &key : plan.add_keys)
        if (acts(key) && !KeyExists(plan, key)) added.push_back(NewForeignKey(plan, key));
    if (cascades.Empty() && added.empty())
    {
      if (changed) SaveForeignKeys();
      return;
    }
    if (plan.operation == "ALTER" && !plan.selected && cascades.IsParent({plan.database, plan.table}))
    {
      auto known = plan;
      known.keeps_parent = cascades.KeepsReferenced({plan.database, plan.table}, SourceColumns({plan.database, plan.table}));
      cascades.Follow(known);
      changed = true;
    }
    else changed |= cascades.Follow(plan);
    if (!added.empty())
    {
      const TableKey child = added.front().child;
      if (cascades.Empty())
        cascades = Cascades({}, folded, [this](const TableKey &table) { return Transferred(table); });
      cascades.Add(std::move(added));
      cascades.CheckCollations(child, TargetColumns(child));
      NameForeignKeys(child);
      changed = true;
    }
    std::vector<TableKey> tables;
    if ((plan.operation == "ALTER" && plan.new_table.empty()) || plan.operation == "CREATE")
      tables.push_back({plan.database, plan.table});
    for (const auto &rename : plan.renames) tables.push_back(rename.second);
    for (const auto &table : tables)
    {
      if (!Transferred(table) || !cascades.IsParent(table)) continue;
      auto columns = TargetColumns(table);
      if (columns.empty() && !plan.renames.empty()) continue;
      for (const auto &child : cascades.Describe(table, columns)) cascades.CheckCollations(child, TargetColumns(child));
      changed = true;
    }
    if (changed) SaveForeignKeys();
  }
  void CheckBinlog(const std::string &bytes)
  {
    Require(packet > 16 && bytes.size() <= ((packet - 16) / 4) * 3,
            "a statement of the source is too big for max_allowed_packet of the target; set it to 128M and restart the transfer");
  }
  void CheckStatements(const std::vector<std::string> &statements, const unsigned char *native_flags = nullptr)
  {
    for (size_t i = 0; i < statements.size(); ++i)
      if (!native_flags || !native_flags[i]) CheckBinlog(statements[i]);
  }
  void Binlog(const std::string &bytes)
  {
    CheckActive();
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
  std::string Snapshot(const std::string &db, const std::string &table)
  {
    if (table.empty()) return {};
    const auto lookup_db = folded ? FoldName(db) : db, lookup_table = folded ? FoldName(table) : table;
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
  void ForgetTables(const DdlPlan &plan)
  {
    std::vector<TableKey> tables{{plan.database, plan.table}, {plan.new_database, plan.new_table}};
    for (const auto &rename : plan.renames)
    {
      tables.push_back(rename.first);
      tables.push_back(rename.second);
    }
    tables.insert(tables.end(), plan.dropped.begin(), plan.dropped.end());
    const auto touched = [&](const std::string &database, const std::string &table) {
      return std::any_of(tables.begin(), tables.end(), [&](const TableKey &key) {
        return SameFolded(key.database, database) && SameFolded(key.table, table);
      });
    };
    for (auto entry = validated.begin(); entry != validated.end();)
      entry = touched(entry->first, entry->second) ? validated.erase(entry) : std::next(entry);
    for (auto entry = described.begin(); entry != described.end();)
      entry = touched(entry->first.database, entry->first.table) ? described.erase(entry) : std::next(entry);
    checked.clear();
    keyless.clear();
    precisions.clear();
    rewrites.clear();
    native.Forget();
  }
  void FinishDdl(const DdlPlan &plan, const SpoolRecord &record)
  {
    Sql("BEGIN");
    ++position_writes;
    Save(record);
    Sql(std::string("DELETE FROM ") + JOURNAL + predicate);
    FollowDdl(plan);
    if (plan.operation == "ALTER" && plan.selected)
      Generated(plan.new_table.empty() ? TableKey{plan.database, plan.table} : TableKey{plan.new_database, plan.new_table});
    Commit();
    checkpoint = {record.sequence, record.source_file, record.source_position};
    staged = checkpoint;
    ForgetTables(plan);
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
  Rows InContext(const Statement &statement, const std::string &sql, const std::string &name, unsigned fields = 0)
  {
    const auto microseconds = std::to_string(1000000 + statement.microseconds).substr(1);
    Sql("SET SESSION sql_mode=" + std::to_string(statement.Mode()) + ",timestamp=" + std::to_string(statement.timestamp) +
        "." + microseconds + ",sql_if_exists=" + (statement.options & kIfExists ? "1" : "0") +
        (statement.time_zone.empty() ? "" : ",time_zone=CONVERT(" + Hex(statement.time_zone) + " USING utf8mb4)"));
    const std::string restore = std::string("SET SESSION sql_mode=") + kSessionMode +
                                ",timestamp=DEFAULT,sql_if_exists=0,time_zone=DEFAULT";
    struct Named
    {
      std::string &tables;
      ~Named() { tables.clear(); }
    } named{tables};
    tables = name;
    Rows rows;
    try { rows = Sql(sql, fields); }
    catch (...)
    {
      tables.clear();
      try { Sql(restore); } catch (...) {}
      throw;
    }
    Sql(restore);
    return rows;
  }
  void ResolvePartitions(const Statement &statement, DdlPlan &plan)
  {
    for (auto &part : plan.partitions.parts)
      for (auto &row : part.second)
        for (auto &value : row)
        {
          const size_t sign = value[0] == '-';
          if (value == "MAXVALUE" || value == "NULL" || value == "DEFAULT" || value == "CURRENT" || value[0] == '\'' ||
              (value.size() > sign && value.find_first_not_of("0123456789", sign) == std::string::npos)) continue;
          const std::string read = "SELECT CAST(" + value + " AS CHAR)";
          const auto found = statement.system_time_zone ?
              Source("SET STATEMENT time_zone='SYSTEM',sql_mode=" + std::to_string(statement.collations.sql_mode) + " FOR " + read, 1) :
              InContext(statement, read, plan.database + "." + plan.table, 1);
          Require(found.size() == 1, "missing value of a partition");
          value = found[0][0].find_first_not_of("-0123456789") == std::string::npos ? found[0][0] : "'" + found[0][0] + "'";
        }
  }
  bool DropPartitions(const DdlPlan &plan, const SpoolRecord &record)
  {
    if (plan.partition_change != "DROP" && plan.partition_change != "TRUNCATE") return false;
    const std::string table = Quote(plan.database) + "." + Quote(plan.table);
    const auto *layout = layouts.Find({plan.database, plan.table});
    std::string condition;
    const bool text = layout && layout->partitions.method == "LIST COLUMNS" ?
        std::any_of(layout->partitions.columns.begin(), layout->partitions.columns.end(),
                    [&](const std::string &name) {
                      const auto found = layout->charsets.find(FoldName(name));
                      return found != layout->charsets.end() && found->second != TableLayout::kOtherLength;
                    }) :
        layout && layout->partitions.method == "RANGE COLUMNS" && !Sql("SELECT 1 FROM information_schema.COLUMNS WHERE CHARACTER_SET_NAME IS NOT NULL AND " +
             AnyCaseFilter(plan.database, plan.table) + " AND LOWER(COLUMN_NAME) IN (" +
             std::accumulate(layout->partitions.columns.begin(), layout->partitions.columns.end(), std::string("''"),
                             [](const std::string &list, const std::string &name) { return list + "," + Hex(FoldName(name)); }) +
             ") LIMIT 1", 1).empty();
    if (!layout || text || !layouts.Certain({plan.database, plan.table}, plan.backlog) || !layout->PartitionRows(plan, condition))
    {
      if (Sql("SELECT 1 FROM " + table + " LIMIT 1", 1).empty()) return false;
      throw std::runtime_error("DT: the source removed partitions of " + plan.database + "." + plan.table + ", and it is not "
                               "known which rows were in them" + (plan.backlog ? ", because it did so before the partitions were read" : "") +
                               "; take a new snapshot");
    }
    Sql("BEGIN");
    if (condition != "FALSE")
    {
      tables = plan.database + "." + plan.table;
      try { Sql("DELETE FROM " + table + " WHERE " + condition); }
      catch (...) { tables.clear(); throw; }
      tables.clear();
    }
    ++position_writes;
    Save(record);
    FollowDdl(plan);
    Commit();
    checkpoint = {record.sequence, record.source_file, record.source_position};
    staged = checkpoint;
    ForgetTables(plan);
    return true;
  }
  void ExecuteDdl(const Statement &statement, const DdlPlan &plan, const SpoolRecord &record, const std::string &marker)
  {
    for (const auto &sql : plan.before) InContext(statement, sql, plan.database + "." + plan.table);
    InContext(statement, plan.sql, plan.database + "." + plan.table);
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
  std::vector<std::string> SwapSnapshots(const DdlPlan &plan)
  {
    std::vector<std::string> out;
    for (const auto &table : plan.swap_tables) out.push_back(Snapshot(table.database, table.table));
    return out;
  }
  static std::string Journal(const Statement &statement)
  {
    std::string out = kStatementFormat;
    for (const auto &cell : {std::to_string(statement.collations.sql_mode), std::to_string(statement.timestamp),
                             std::to_string(statement.microseconds), std::to_string(statement.options),
                             std::string(statement.collations.utf8_names ? "1" : "0"), statement.collations.table,
                             statement.collations.utf8mb4, statement.collations.utf8mb3, statement.time_zone,
                             statement.database, statement.query})
      Cell(out, cell);
    Cell(out, statement.collations.first_timestamp);
    Cell(out, statement.backlog ? "1" : "0");
    Cell(out, statement.collations.utf8);
    Cell(out, statement.system_time_zone ? "1" : "0");
    return out;
  }
  Statement ReadJournal(const std::string &text) const
  {
    Statement out;
    if (text.rfind(kStatementFormat, 0) != 0)
    {
      out.query = text;
      out.database = selection ? std::string() : database;
      out.collations.utf8_names = true;
      return out;
    }
    const auto cells = SplitCells(text.substr(std::string(kStatementFormat).size()));
    Require(cells.size() == 15, "damaged DDL journal");
    out.collations.sql_mode = Number(cells[0]);
    out.timestamp = static_cast<uint32_t>(Number(cells[1]));
    out.microseconds = static_cast<uint32_t>(Number(cells[2]));
    out.options = static_cast<uint32_t>(Number(cells[3]));
    out.collations.explicit_timestamp = out.options & kExplicitTimestamp;
    out.collations.utf8_names = cells[4] == "1";
    out.collations.table = cells[5];
    out.collations.utf8mb4 = cells[6];
    out.collations.utf8mb3 = cells[7];
    out.time_zone = cells[8];
    out.database = cells[9];
    out.query = cells[10];
    out.collations.first_timestamp = cells[11];
    out.backlog = cells[12] == "1";
    out.collations.utf8 = cells[13];
    out.system_time_zone = cells[14] == "1";
    return out;
  }
  void InsertJournal(const std::string &journal, const SpoolRecord &record,
                     const std::string &before, const std::string &before_new)
  {
    Sql(std::string("INSERT INTO ") + JOURNAL + " VALUES (" + Hex(stream) + "," +
        std::to_string(record.sequence) + "," + Hex(record.source_file) + "," +
        std::to_string(record.source_position) + "," + Hex(journal) + "," + Hex(before) +
        "," + Hex(before_new) + ",X'',X'',0)");
  }
  void ExecuteSwap(const DdlPlan &plan, const SpoolRecord &record, const std::string &after)
  {
    Sql(plan.sql + ", " + ServiceTable(SWAP_PENDING) + " TO " + ServiceTable(SWAP_FINISHED));
    CompleteSwap(plan, record, after);
  }
  void CompleteSwap(const DdlPlan &plan, const SpoolRecord &record, const std::string &after)
  {
    RetryLockConflicts(lock_retry, [&] {
      Require(JoinTables(SwapSnapshots(plan)) == after, "RENAME result differs from the expected tables");
      Sql(std::string("UPDATE ") + JOURNAL + " SET `after_table`=" + Hex(after) +
          ",`done`=1" + predicate);
      Require(mysql_affected_rows(mysql) == 1, "DDL journal row changed or disappeared");
    });
    FinishDdl(plan, record);
  }
  void Swap(const Statement &statement, const DdlPlan &plan, const SpoolRecord &record)
  {
    const auto tables = SwapSnapshots(plan);
    const auto before = JoinTables(tables);
    const auto after = JoinTables(SwappedTables(tables, plan.swap_moves));
    ClearMarker();
    Sql("DROP TABLE IF EXISTS " + ServiceTable(SWAP_PENDING) + ", " + ServiceTable(SWAP_FINISHED));
    Sql("CREATE TABLE " + ServiceTable(SWAP_PENDING) + " (`id` INT PRIMARY KEY) ENGINE=DuckDB");
    InsertJournal(Journal(statement), record, before, after);
    ExecuteSwap(plan, record, after);
  }
  void RecoverSwap(const DdlPlan &plan, const SpoolRecord &record,
                   const std::vector<std::string> &row)
  {
    const auto &before = row[4], &after = row[5];
    const auto current = JoinTables(SwapSnapshots(plan));
    if (row[8] == "1")
    {
      Require(row[6] == after && current == after, "DDL journal does not match the renamed tables");
      FinishDdl(plan, record);
      return;
    }
    const bool pending = !Snapshot("_duckdb_cdc", SWAP_PENDING).empty();
    const bool finished = !Snapshot("_duckdb_cdc", SWAP_FINISHED).empty();
    if (SwapRecoveryAction(pending, finished, before, after, current) == DdlRecoveryAction::Execute)
      ExecuteSwap(plan, record, after);
    else
      CompleteSwap(plan, record, after);
  }
  std::vector<std::vector<std::string>> Types(const std::string &table)
  {
    return Sql("SELECT COLUMN_NAME,COLUMN_TYPE,IS_NULLABLE,COALESCE(COLLATION_NAME,'') FROM information_schema.COLUMNS "
               "WHERE " + TableFilter("_duckdb_cdc", table) + " ORDER BY ORDINAL_POSITION", 4);
  }
  static bool ConvertsColumns(const DdlPlan &plan, const Rows &before, const Rows &after)
  {
    const auto find = [](const Rows &rows, const std::string &name) {
      return std::find_if(rows.begin(), rows.end(), [&](const std::vector<std::string> &row) {
        return SameFolded(row[0], name);
      });
    };
    for (const auto &column : plan.changed)
    {
      const auto old = find(before, column.first), now = find(after, column.second);
      if (old == before.end() || now == after.end()) continue;
      if ((*old)[1] != (*now)[1] || (*old)[3] != (*now)[3] || ((*old)[2] == "YES" && (*now)[2] == "NO")) return true;
    }
    return false;
  }
  bool ChangesTimestamps(const DdlPlan &plan, const Rows &before, const Rows &after)
  {
    const auto timestamp = [](const Rows &rows, const std::string &name) {
      for (const auto &row : rows)
        if (SameFolded(row[0], name)) return row[1].rfind("timestamp", 0) == 0;
      return false;
    };
    for (const auto &column : plan.changed)
      if (timestamp(before, column.first) != timestamp(after, column.second)) return true;
    return false;
  }
  void CheckFilledNulls(const Statement &statement, const DdlPlan &plan, const Rows &before, const Rows &after)
  {
    constexpr uint64_t strict = uint64_t(3) << 21;
    if (!plan.adds || (statement.collations.sql_mode & strict)) return;
    for (const auto &column : plan.changed)
    {
      const auto nullable = [](const Rows &rows, const std::string &name) {
        for (const auto &row : rows)
          if (SameFolded(row[0], name)) return row[2] == "YES";
        return false;
      };
      if (!nullable(before, column.first) || nullable(after, column.second)) continue;
      if (!Sql("SELECT 1 FROM " + Quote(plan.database) + "." + Quote(plan.table) + " WHERE " + Quote(column.first) +
               " IS NULL LIMIT 1", 1).empty())
        throw std::runtime_error("DT: " + plan.database + "." + plan.table + " got a new column, and in the same ALTER `" +
                                 column.first + "` became NOT NULL without a strict sql_mode; the values that replaced its "
                                 "NULLs on the source are not known, take a new snapshot");
    }
  }
  static std::vector<std::string> ColumnsIn(const std::string &before)
  {
    std::vector<std::string> out;
    constexpr size_t fields = 4;
    const auto cells = SplitCells(before);
    for (size_t i = 0; i + 1 < cells.size(); i += fields) out.push_back(cells[i].substr(1));
    if (!before.empty() && FoldName(LastCell(before)).find("primary key (") != std::string::npos) out.push_back(kPrimaryKey);
    return out;
  }
  void CreateProbe(const std::string &definition)
  {
    Sql("SET SESSION sql_mode='NO_BACKSLASH_ESCAPES'");
    try { Sql("CREATE TABLE " + ServiceTable(DDL_PROBE) + definition); }
    catch (...)
    {
      Sql(std::string("SET SESSION sql_mode=") + kSessionMode);
      throw;
    }
    Sql(std::string("SET SESSION sql_mode=") + kSessionMode);
  }
  void LoseLetters(DdlPlan &plan, bool first)
  {
    plan.before.clear();
    const auto *layout = layouts.Find({plan.database, plan.table});
    const auto old = [&](const std::string &name) {
      if (!layout) return std::string();
      const auto found = layout->charsets.find(FoldName(name));
      return found == layout->charsets.end() || found->second == TableLayout::kOtherLength ? std::string() : found->second;
    };
    std::map<std::string, std::string> wanted;
    if (!plan.convert_charset.empty() && !Utf8Charset(plan.convert_charset))
      for (const auto &name : TextColumns({plan.database, plan.table})) wanted[FoldName(name)] = plan.convert_charset;
    for (const auto &names : plan.changed)
      for (const auto &text : plan.texts) if (SameFolded(text.first, names.second)) wanted[FoldName(names.first)] = text.second;
    if (wanted.empty()) return;
    const std::string table = Quote(plan.database) + "." + Quote(plan.table);
    std::string set, where, times;
    for (const auto &row : Sql("SELECT COLUMN_NAME,IFNULL(CHARACTER_SET_NAME,''),DATA_TYPE,EXTRA FROM information_schema.COLUMNS WHERE " +
                               AnyCaseFilter(plan.database, plan.table), 4))
    {
      const auto column = Quote(row[0]);
      if (FoldName(row[3]).find("on update") != std::string::npos) times += "," + column + "=" + column;
      const auto found = wanted.find(FoldName(row[0]));
      if (found == wanted.end()) continue;
      if (row[2] == "enum" || row[2] == "set")
      {
        if (first && !found->second.empty() &&
            !Sql("SELECT 1 FROM " + table + " WHERE BINARY CONCAT(" + column + ")<>BINARY " +
                 "CONVERT(CONVERT(CONCAT(" + column + ") USING " + found->second + ") USING utf8mb4) LIMIT 1", 1).empty())
          throw std::runtime_error("DT: the source has lost letters of `" + row[0] + "` of " + plan.database + "." + plan.table + " in a change "
                                   "to a smaller character set, which cannot be repeated for this type; take a new snapshot");
        continue;
      }
      const auto before = old(row[0]);
      const bool bytes = row[2].find("blob") != std::string::npos || row[2].find("binary") != std::string::npos;
      const auto text = [&](const std::string &charset) { return "CONVERT(CONVERT(" + column + " USING " + charset + ") USING utf8mb4)"; };
      const bool to_bytes = std::any_of(plan.changed.begin(), plan.changed.end(), [&](const auto &names) {
        return SameFolded(names.first, row[0]) &&
               std::find(plan.binary.begin(), plan.binary.end(), names.second) != plan.binary.end();
      });
      if (first && ((bytes && !found->second.empty()) || (to_bytes && !before.empty())) &&
          !Sql("SELECT 1 FROM " + table + " WHERE LENGTH(" + (bytes ? text("latin1") : column) + ")<>" +
               (bytes ? "LENGTH(" : "CHAR_LENGTH(") + column + ") LIMIT 1", 1).empty() && (to_bytes != bytes))
        throw std::runtime_error("DT: `" + row[0] + "` of " + plan.database + "." + plan.table + " changes between bytes and text that "
                                 "is not UTF-8, which cannot be repeated for letters outside ASCII; take a new snapshot");
      for (const auto &limit : plan.shortened)
        if (first && !bytes && !row[1].empty() &&
            std::any_of(plan.changed.begin(), plan.changed.end(), [&](const auto &names) {
              return SameFolded(names.first, row[0]) && SameFolded(names.second, limit.column);
            }) &&
            !Sql("SELECT 1 FROM " + table + " WHERE " + (limit.letters ? "CHAR_LENGTH(" + column + ")" :
                 "LENGTH(CONVERT(" + column + " USING " + found->second + "))") + ">" + std::to_string(limit.size) + " LIMIT 1", 1).empty())
          throw std::runtime_error("DT: the source has cut texts in `" + row[0] + "` of " + plan.database + "." + plan.table +
                                   " to a shorter type, which cannot be repeated exactly; take a new snapshot");
      if (before == found->second) continue;
      if (bytes || row[1].empty() || found->second.empty()) continue;
      set += (set.empty() ? "" : ",") + column + "=" + text(found->second);
      where += (where.empty() ? "" : " OR ") + ("BINARY " + column + "<>BINARY " + text(found->second));
    }
    if (!set.empty()) plan.before.push_back("UPDATE " + table + " SET " + set + times + " WHERE " + where);
  }
  void Prepare(Statement &statement, DdlPlan &plan, const std::string &before, bool *timestamps = nullptr)
  {
    if (plan.operation != "ALTER") return;
    LoseLetters(plan, timestamps != nullptr);
    const auto definition = FoldName(LastCell(before));
    for (const auto &name : plan.dropped_indexes)
      if (definition.find("unique key " + FoldName(Quote(name)) + " (") != std::string::npos)
        plan.body += (plan.body.empty() ? " DROP INDEX " : ", DROP INDEX ") + Quote(name);
    if (!plan.changed.empty())
    {
      const std::string probe = ServiceTable(DDL_PROBE), drop = "DROP TABLE IF EXISTS " + probe,
                      name = plan.database + "." + plan.table;
      Sql(drop);
      CreateProbe(LastCell(before));
      const auto old = Types(DDL_PROBE);
      InContext(statement, "ALTER TABLE " + probe + plan.body + ", ALGORITHM=COPY", name);
      const auto now = Types(DDL_PROBE);
      Sql(drop);
      plan.converts |= ConvertsColumns(plan, old, now);
      if (timestamps)
      {
        *timestamps = ChangesTimestamps(plan, old, now);
        CheckFilledNulls(statement, plan, old, now);
      }
    }
    statement.converts = plan.converts;
    if (plan.converts) plan.body += ", ALGORITHM=COPY";
    plan.sql = "ALTER TABLE " + Quote(plan.database) + "." + Quote(plan.table) + plan.body +
               (plan.new_table.empty() ? "" : ", RENAME TO " + Quote(plan.new_database) + "." + Quote(plan.new_table));
    plan.nothing = plan.body.empty();
  }
  bool LooksApplied(const Statement &statement, const DdlPlan &plan, const std::string &before, const std::string &current)
  {
    const std::string probe = ServiceTable(DDL_PROBE), drop = "DROP TABLE IF EXISTS " + probe,
                      name = plan.database + "." + plan.table;
    const bool create = plan.operation == "CREATE";
    Sql(drop);
    if (create) InContext(statement, "CREATE TABLE " + probe + plan.body, name);
    else CreateProbe(LastCell(before));
    const auto copy = Snapshot("_duckdb_cdc", DDL_PROBE);
    if (create)
    {
      Sql(drop);
      return NeutralSequences(copy) == NeutralSequences(current) &&
             Sql("SELECT 1 FROM " + Quote(plan.database) + "." + Quote(plan.table) + " LIMIT 1", 1).empty();
    }
    InContext(statement, "ALTER TABLE " + probe + plan.body, name);
    const auto altered = Snapshot("_duckdb_cdc", DDL_PROBE);
    Sql(drop);
    return AlterApplied(before, copy, altered, current);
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
    PrepareSourceState();
    const auto &row = rows.front();
    SpoolRecord record{Number(row[0]), row[1], Number(row[2]), {}};
    Require(checkpoint.sequence != std::numeric_limits<uint64_t>::max() &&
            record.sequence == checkpoint.sequence + 1 && (row[8] == "0" || row[8] == "1"),
            "DDL journal checkpoint mismatch");
    auto statement = ReadJournal(row[3]);
    const bool old_format = row[3].rfind(kStatementFormat, 0) != 0;
    auto plan = Plan(statement);
    if (plan.conditional)
    {
      statement.collations.columns = ColumnsIn(row[4]);
      plan = Plan(statement);
    }
    Require(plan.selected, "DDL journal outside table selection");
    Require(!old_format || plan.journal == row[3], "noncanonical DDL journal");
    if (!plan.swap_moves.empty())
    {
      RecoverSwap(plan, record, row);
      return;
    }
    ResolvePartitions(statement, plan);
    if (row[8] == "0" && (plan.dropped.size() > 1 || (plan.operation == "CREATE" && plan.replace)))
    {
      if (!plan.dropped.empty() && !plan.if_exists) plan.sql.replace(0, 10, "DROP TABLE IF EXISTS");
      if (plan.replace) Sql("DROP TABLE IF EXISTS " + Quote(plan.database) + "." + Quote(plan.table));
      ExecuteDdl(statement, plan, record, MarkerText(record, row[3], row[4], row[5]));
      return;
    }
    Prepare(statement, plan, row[4]);
    plan.existed = plan.operation == "CREATE" && plan.if_exists && !row[4].empty();
    if (plan.existed) plan.add_keys.clear();
    auto current = Snapshot(plan.database, plan.table);
    auto current_new = Snapshot(plan.new_database, plan.new_table);
    auto marker = MarkerText(record, row[3], row[4], row[5]);
    const bool ran = row[8] == "0" && ddl_directory.fd >= 0 &&
                     DdlMarkerMatches(ddl_directory, marker);
    auto action = RecoveryAction(plan.operation, row[8] == "1", row[4], row[5],
                                 row[6], row[7], current, current_new, ran);
    if (old_format) CheckOldCreate(plan);
    if (old_format && action == DdlRecoveryAction::Execute && plan.operation == "CREATE" && (plan.needs_utf8mb4 || plan.needs_table))
    {
      const auto collation = TableCollation(Source("SELECT TABLE_COLLATION FROM information_schema.TABLES WHERE " +
                                                   AnyCaseFilter(plan.database, plan.table), 1));
      statement.collations.table = statement.collations.utf8mb4 = collation;
      plan = Plan(statement);
    }
    const bool renames_columns = std::any_of(plan.changed.begin(), plan.changed.end(), [](const auto &names) {
      return !SameFolded(names.first, names.second);
    });
    if (action == DdlRecoveryAction::Execute && plan.operation == "ALTER" && renames_columns &&
        LooksApplied(statement, plan, row[4], current))
    {
      if (!ran) AmbiguousDdl();
      action = DdlRecoveryAction::Finish;
    }
    if (action == DdlRecoveryAction::Compare)
    {
      const bool renamed = plan.operation == "ALTER" && current.empty();
      if (!LooksApplied(statement, plan, row[4], renamed ? current_new : current)) AmbiguousDdl();
      if (!renamed && !plan.new_table.empty())
        Sql("RENAME TABLE " + Quote(plan.database) + "." + Quote(plan.table) + " TO " + Quote(plan.new_database) + "." +
            Quote(plan.new_table));
      action = DdlRecoveryAction::Finish;
    }
    if (action == DdlRecoveryAction::Execute) ExecuteDdl(statement, plan, record, marker);
    else if (action == DdlRecoveryAction::Finish) CompleteDdl(plan, record);
    else
    {
      VerifyDdl(plan, current, current_new);
      FinishDdl(plan, record);
    }
  }
  DdlPlan Plan(const Statement &statement) const
  {
    auto plan = selection ? PlanFilteredDdl(statement.query, statement.database, *selection, statement.collations) :
                            PlanDdl(statement.query, statement.database, database, folded, statement.collations);
    plan.backlog = statement.backlog;
    plan.timestamp = statement.timestamp;
    return plan;
  }
  std::string SourceCollation(const DdlPlan &plan)
  {
    if (const auto *known = layouts.Database(plan.database)) return *known;
    const auto found = Source("SELECT DEFAULT_COLLATION_NAME FROM information_schema.SCHEMATA WHERE " +
                              std::string(folded ? "LOWER(SCHEMA_NAME)=" + Hex(FoldName(plan.database)) :
                                                   "SCHEMA_NAME=" + Hex(plan.database)), 1);
    if (found.size() != 1 || found[0][0].empty())
      throw std::runtime_error("DT: the source account does not see the default collation of database " +
                               plan.database + ", which the table " + plan.table + " uses; grant it REFERENCES on "
                               "this database, with sql_log_bin=0 in that session");
    return found[0][0];
  }
  static std::string TableCollation(const Rows &rows) { return rows.size() == 1 ? rows[0][0] : std::string(); }
  std::string CollationName(const char *charset, unsigned id)
  {
    auto found = Sql("SELECT FULL_COLLATION_NAME FROM information_schema.COLLATION_CHARACTER_SET_APPLICABILITY "
                     "WHERE CHARACTER_SET_NAME='" + std::string(charset) + "' AND ID=" + std::to_string(id), 1);
    if (found.size() != 1)
      throw std::runtime_error("DT: the target does not know the default " + std::string(charset) + " collation of the source");
    return found[0][0];
  }
  DdlCollations SourceCollations(const DdlPlan &plan, const QueryEvent &event)
  {
    DdlCollations out;
    if (plan.needs_utf8mb4)
    {
      out.utf8mb4 = CollationName("utf8mb4", event.utf8mb4_collation);
      out.utf8mb3 = CollationName("utf8mb3", event.utf8mb3_collation);
    }
    if (plan.needs_table)
    {
      out.table = SourceCollation(plan);
    }
    return out;
  }
  void CheckOldCreate(const DdlPlan &plan)
  {
    if (plan.operation != "CREATE" || (!plan.needs_utf8mb4 && !plan.needs_table)) return;
    const std::string query = "SELECT TABLE_COLLATION FROM information_schema.TABLES WHERE " +
                              AnyCaseFilter(plan.database, plan.table);
    const auto source = TableCollation(Source(query, 1)), target = TableCollation(Sql(query, 1));
    if (source.empty() || (!target.empty() && source != target))
      throw std::runtime_error("DT: an older version started to create " + plan.database + "." + plan.table +
                               " without the collation of the source" + (source.empty() ? "" : " " + source) +
                               "; take a new snapshot");
  }
  void Database(DdlPlan &plan, const QueryEvent &event, const SpoolRecord &record)
  {
    const bool create = plan.operation == "CREATE DATABASE";
    if (create && plan.collation.empty() && event.server_collation)
    {
      const auto name = Sql("SELECT FULL_COLLATION_NAME FROM information_schema.COLLATION_CHARACTER_SET_APPLICABILITY WHERE ID=" +
                            std::to_string(event.server_collation), 1);
      if (name.size() == 1) plan.collation = name[0][0];
    }
    if (plan.selected && plan.DropsDatabase())
    {
      std::string tables;
      for (const auto &table : TransferredTables())
        if (plan.Drops(table, folded)) tables += (tables.empty() ? "" : ", ") + Quote(table.database) + "." + Quote(table.table);
      if (!tables.empty()) Sql("DROP TABLE IF EXISTS " + tables);
      const std::string schema = "=" + Hex(plan.database);
      if (Sql("SELECT 1 FROM information_schema.TABLES WHERE TABLE_SCHEMA" + schema + " UNION ALL SELECT 1 FROM "
              "information_schema.ROUTINES WHERE ROUTINE_SCHEMA" + schema + " UNION ALL SELECT 1 FROM "
              "information_schema.EVENTS WHERE EVENT_SCHEMA" + schema + " LIMIT 1", 1).empty())
        Sql("DROP DATABASE IF EXISTS " + Quote(plan.database));
    }
    if (plan.backlog && layouts.Pending() && plan.operation == "ALTER DATABASE" && !plan.collation.empty() && layouts.CreatedIn(plan.database))
      throw std::runtime_error("DT: the source changed the character set of the database " + plan.database + " after the snapshot and "
                               "before the tables of the source were read, and created tables there; take a new snapshot");
    if (plan.selected && create) Sql("CREATE DATABASE IF NOT EXISTS " + Quote(plan.database));
    PassDdl(plan, record);
    validated.clear();
    described.clear();
    keyless.clear();
    precisions.clear();
  }
  void PassDdl(const DdlPlan &plan, const SpoolRecord &record)
  {
    Sql("BEGIN");
    ++position_writes;
    Save(record);
    FollowDdl(plan);
    Commit();
    checkpoint = {record.sequence, record.source_file, record.source_position};
    staged = checkpoint;
    if (!plan.table.empty()) ForgetTables(plan);
  }
  void NoteSkipped(const std::string &what, const SpoolRecord &record, bool changes_queries)
  {
    ++skipped_ddl;
    NoteSkippedDdl(what + " at " + record.source_file + ":" + std::to_string(record.source_position), changes_queries);
  }
  bool HasUniqueIndex(const TableKey &table, const std::string &name)
  {
    return !Sql("SELECT 1 FROM information_schema.STATISTICS WHERE NON_UNIQUE=0 AND INDEX_NAME<>'PRIMARY' AND "
                "INDEX_NAME=CONVERT(" + Hex(name) + " USING utf8mb4) AND " +
                AnyCaseFilter(table.database, table.table) + " LIMIT 1", 1).empty();
  }
  static bool TwoBytes(const std::string &text)
  {
    bool out = !text.empty() && text.size() % 2 == 0;
    for (size_t i = 0; out && i < text.size(); i += 2)
      out = static_cast<unsigned char>(text[i]) < 0x20 && text[i] != '\t' && text[i] != '\n' && text[i] != '\r';
    return out;
  }
  static bool Plain(std::string_view text)
  {
    unsigned char high = 0;
    for (unsigned char c : text) high |= c;
    return high < 0x80 && (text.empty() || static_cast<unsigned char>(text[0]) >= 0x20);
  }
  static bool Ascii(const std::string &text)
  {
    return std::none_of(text.begin(), text.end(), [](char c) { return static_cast<unsigned char>(c) >= 0x80; });
  }
  void ToUtf8(Statement &statement, unsigned client_collation)
  {
    statement.collations.utf8_names = false;
    if (Ascii(statement.query)) return;
    const auto charset = Sql("SELECT CHARACTER_SET_NAME FROM information_schema.COLLATION_CHARACTER_SET_APPLICABILITY "
                             "WHERE ID=" + std::to_string(client_collation), 1);
    if (charset.size() != 1) return;
    const auto &name = charset[0][0];
    for (size_t at = 0; name != "utf8mb4" && (at = statement.query.find('_', at)) != std::string::npos; ++at)
    {
      const size_t quote = statement.query.find('\'', at);
      if ((at && (std::isalnum(static_cast<unsigned char>(statement.query[at - 1])) || statement.query[at - 1] == '`')) ||
          quote == std::string::npos ||
          std::any_of(statement.query.begin() + static_cast<std::ptrdiff_t>(at) + 1, statement.query.begin() + static_cast<std::ptrdiff_t>(quote),
                      [](char c) { return !std::isalnum(static_cast<unsigned char>(c)) && c != ' '; })) continue;
      const auto text = statement.query.substr(quote + 1, statement.query.find('\'', quote + 1) - quote - 1);
      if (!Ascii(text))
        throw std::runtime_error("DT: a client that does not use UTF-8 ran DDL with a text like " + statement.query.substr(at, quote - at) +
                                 "'...' with letters outside ASCII, which cannot be read safely; take a new snapshot");
    }
    if (name != "utf8mb4" && name != "utf8mb3" && name != "binary")
    {
      const std::string bytes = Hex(statement.query), text = "CONVERT(CONVERT(" + bytes + " USING " + name + ") USING utf8mb4)";
      const auto converted = Sql("SELECT " + text + ",CAST(CONVERT(" + text + " USING " + name + ") AS BINARY)=" + bytes, 2);
      if (converted.size() != 1 || converted[0][1] != "1") return;
      statement.query = converted[0][0];
    }
    statement.collations.utf8_names = true;
  }
  Rows Offsets(const std::function<Rows(const std::string &, unsigned)> &ask, const std::string &zone = "SYSTEM")
  {
    const auto name = Hex(zone);
    return ask("WITH RECURSIVE a AS (SELECT 0 AS n UNION ALL SELECT n+1 FROM a WHERE n<899), "
               "b AS (SELECT n*4+k AS w FROM a,(SELECT 0 AS k UNION ALL SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT 3) AS part), "
               "c AS (SELECT w,TIMEDIFF(CONVERT_TZ('1970-01-02 00:00:00' + INTERVAL w WEEK,'+00:00'," + name + "),"
               "'1970-01-02 00:00:00' + INTERVAL w WEEK) AS o FROM b WHERE w<3500), "
               "d AS (SELECT w,o,LAG(o) OVER (ORDER BY w) AS p FROM c) "
               "SELECT CONCAT(w,' ',o) FROM d WHERE p IS NULL OR p<>o ORDER BY w", 1);
  }
  Rows source_offsets, target_offsets;
  void UseTimeZone(Statement &statement, const DdlPlan &plan, bool timestamps)
  {
    if (statement.time_zone != "SYSTEM") return;
    if (source_offsets.empty())
    {
      source_offsets = Offsets([this](const std::string &query, unsigned fields) { return Source(query, fields); });
      target_offsets = Offsets([this](const std::string &query, unsigned fields) { return Sql(query, fields); });
    }
    if (source_offsets == target_offsets) return;
    if ((timestamps || (plan.operation == "ALTER" && plan.literal_timestamp)) && source_offsets.size() != 1)
      throw std::runtime_error("DT: " + plan.operation + " of " + plan.database + "." + plan.table + " has or converts "
                               "TIMESTAMP values in the system time zone of the source, and the target has "
                               "another one; start the target in the same time zone");
    statement.system_time_zone = true;
    const std::string moment = "'1970-01-01 00:00:00' + INTERVAL " + std::to_string(statement.timestamp) + " SECOND";
    statement.time_zone = Source("SELECT TIME_FORMAT(TIMEDIFF(CONVERT_TZ(" + moment + ",'+00:00','SYSTEM')," + moment +
                                 "),'%H:%i')", 1).at(0).at(0);
    if (statement.time_zone.front() != '-') statement.time_zone.insert(0, "+");
  }
  std::vector<TableKey> Selected(std::vector<TableKey> tables) const
  {
    tables.erase(std::remove_if(tables.begin(), tables.end(), [this](const TableKey &table) { return !Transferred(table); }),
                 tables.end());
    return tables;
  }
  bool SeparateSequences(Statement &statement, DdlPlan &plan)
  {
    const auto sequence = [this](const TableKey &table) { return layouts.IsSequence(table); };
    std::string kept;
    std::vector<TableKey> dropped;
    for (const auto &table : plan.dropped)
      if (sequence(table)) dropped.push_back(table);
      else kept += (kept.empty() ? (plan.if_exists ? "DROP TABLE IF EXISTS " : "DROP TABLE ") : ", ") + Quote(table.database) + "." + Quote(table.table);
    std::vector<std::pair<TableKey, TableKey>> renamed;
    if (plan.operation == "RENAME")
      for (const auto &rename : plan.renames)
      {
        const bool moved = std::any_of(renamed.begin(), renamed.end(), [&](const auto &earlier) {
          return earlier.second.database == rename.first.database && earlier.second.table == rename.first.table;
        });
        if (moved || sequence(rename.first)) renamed.push_back(rename);
        else kept += (kept.empty() ? (plan.if_exists ? "RENAME TABLE IF EXISTS " : "RENAME TABLE ") : ", ") + Quote(rename.first.database) + "." +
                     Quote(rename.first.table) + " TO " + Quote(rename.second.database) + "." + Quote(rename.second.table);
      }
    if (dropped.empty() && renamed.empty()) return false;
    DdlPlan sequences;
    sequences.backlog = backlog;
    sequences.dropped_sequences = std::move(dropped);
    sequences.renamed_sequences = std::move(renamed);
    if (!kept.empty())
    {
      statement.query = std::move(kept);
      statement.collations.utf8_names = true;
      statement.collations.sql_mode |= kNoBackslashEscapes;
      plan = Plan(statement);
      plan.dropped_sequences = std::move(sequences.dropped_sequences);
      plan.renamed_sequences = std::move(sequences.renamed_sequences);
      return false;
    }
    plan = std::move(sequences);
    return true;
  }
  bool DropMissingRenames(Statement &statement, const DdlPlan &plan)
  {
    std::map<std::pair<std::string, std::string>, bool> present;
    const auto key = [&](const TableKey &table) {
      return folded ? std::make_pair(FoldName(table.database), FoldName(table.table)) : std::make_pair(table.database, table.table);
    };
    std::string kept;
    bool changed = false;
    for (const auto &rename : plan.renames)
    {
      if (!Transferred(rename.first) && !Transferred(rename.second)) continue;
      const auto known = present.find(key(rename.first));
      const bool exists = known != present.end() ? known->second :
                          !Transferred(rename.first) || !Snapshot(rename.first.database, rename.first.table).empty();
      if (!exists)
      {
        changed = true;
        continue;
      }
      present[key(rename.first)] = false;
      present[key(rename.second)] = true;
      kept += (kept.empty() ? "RENAME TABLE " : ", ") + Quote(rename.first.database) + "." + Quote(rename.first.table) +
              " TO " + Quote(rename.second.database) + "." + Quote(rename.second.table);
    }
    if (changed) statement.query = kept;
    return changed;
  }
  void FollowFilled(const DdlPlan &plan)
  {
    Sql("BEGIN");
    FollowDdl(plan);
    Commit();
    ForgetTables(plan);
  }
  void CheckBacklog(const DdlPlan &plan)
  {
    if (!plan.backlog || !layouts.Pending()) return;
    const auto text = [this](const TableKey &table) {
      const auto *layout = layouts.Find(table);
      return layout && !layout->charsets.empty();
    };
    const TableKey altered{plan.database, plan.table};
    bool doubtful = false;
    if (plan.operation == "ALTER" && !layouts.Certain(altered, true))
    {
      const auto columns = TextColumns(altered);
      const auto *layout = layouts.Find(altered);
      const auto other = [&](const std::string &name) { return layout && layout->charsets.count(FoldName(name)); };
      const bool any_other = layout && (!layout->charsets.empty() || !layout->collation.empty());
      if (!columns.empty() && (!plan.convert_charset.empty() || !plan.collation.empty()))
        doubtful = any_other || !Utf8Charset(plan.convert_charset) || !Utf8Charset(CollationCharset(plan.collation));
      for (const auto &names : plan.changed)
      {
        const auto text = std::find_if(plan.texts.begin(), plan.texts.end(),
                                       [&](const auto &column) { return SameFolded(column.first, names.second); });
        if (text == plan.texts.end()) doubtful |= !SameFolded(names.first, names.second) && (other(names.first) || other(names.second));
        else doubtful |= !text->second.empty() ||
            (any_other && std::any_of(columns.begin(), columns.end(), [&](const auto &column) { return SameFolded(column, names.first); }));
      }
    }
    for (const auto &rename : plan.renames) doubtful |= (text(rename.first) || text(rename.second)) && !layouts.Certain(rename.first, true);
    if (doubtful)
      throw std::runtime_error("DT: " + plan.operation + " of " + plan.database + "." + plan.table + " ran on the source after the snapshot "
                               "and before the tables of the source were read, and it may have changed the character set of text, so "
                               "the character set of earlier rows is not known; take a new snapshot now, after this statement");
  }
  bool Utf8IsUtf8mb4(const DdlPlan &plan)
  {
    const auto filter = AnyCaseFilter(plan.database, plan.table);
    std::string names;
    for (const auto &name : plan.utf8_columns) names += (names.empty() ? "" : ",") + Hex(FoldName(name));
    const auto columns = plan.utf8_table ? "(SELECT COUNT(*) FROM information_schema.TABLES WHERE " + filter + " AND TABLE_COLLATION LIKE 'utf8mb" :
                         "(SELECT COUNT(*) FROM information_schema.COLUMNS WHERE " + filter + " AND LOWER(COLUMN_NAME) IN (" +
                             (names.empty() ? "''" : names) + ") AND COLLATION_NAME LIKE 'utf8mb";
    const auto found = Source("SELECT @@global.old_mode LIKE '%UTF8_IS_UTF8MB3%'," + columns + "3%')," + columns + "4%')", 3).at(0);
    const bool three = Number(found[1]) != 0, four = Number(found[2]) != 0;
    return three == four ? found[0] != "1" : four;
  }
  void Ddl(const SpoolRecord &record, const QueryEvent &event, bool filled)
  {
    Duration duration{timings.ddl_us};
    Statement statement;
    statement.database = event.database;
    bool sets_mode = false;
    statement.query = WithoutSetStatement(event.query, &sets_mode);
    statement.time_zone = event.time_zone;
    statement.timestamp = event.timestamp;
    statement.microseconds = event.microseconds;
    statement.options = event.options;
    statement.collations.sql_mode = event.sql_mode;
    statement.collations.explicit_timestamp = event.options & kExplicitTimestamp;
    statement.backlog = backlog;
    ToUtf8(statement, event.client_collation);
    const auto sequence_replaces = [](const TableKey &table) {
      throw std::runtime_error("DT: a sequence of the source took the name of the table " + table.database + "." + table.table + "; drop the table on "
                               "the target if it is not needed, then switch the data transfer OFF and ON");
    };
    if (const auto skipped = myduck::cdc::SkipDdl(statement.query, statement.database, statement.collations.utf8_names))
    {
      std::string drops;
      if (!skipped->dropped_indexes.empty() && Transferred(skipped->table))
        for (const auto &name : skipped->dropped_indexes)
          if (HasUniqueIndex(skipped->table, name)) drops += (drops.empty() ? " DROP INDEX " : ", DROP INDEX ") + Quote(name);
      for (const auto &sequence : Selected(skipped->new_sequences))
        if (!layouts.IsSequence(sequence) && !Snapshot(sequence.database, sequence.table).empty())
        {
          if (skipped->replaces) sequence_replaces(sequence);
          PassDdl({}, record);
          return;
        }
      if (drops.empty())
      {
        DdlPlan touched;
        touched.backlog = backlog;
        touched.new_sequences = Selected(skipped->new_sequences);
        touched.dropped_sequences = skipped->dropped_sequences;
        PassDdl(touched, record);
        touched.database = skipped->table.database;
        touched.table = skipped->table.table;
        if (!touched.table.empty()) ForgetTables(touched);
        NoteSkipped(skipped->what, record, skipped->changes_queries);
        return;
      }
      statement.query = "ALTER TABLE " + Quote(skipped->table.database) + "." + Quote(skipped->table.table) + drops;
      statement.collations.sql_mode |= kNoBackslashEscapes;
    }
    auto plan = Plan(statement);
    if (plan.selected && layouts.IsSequence(plan.like) && plan.replace && !Snapshot(plan.database, plan.table).empty())
      sequence_replaces({plan.database, plan.table});
    if (plan.selected && layouts.IsSequence(plan.like))
    {
      DdlPlan sequence;
      sequence.new_sequences.push_back({plan.database, plan.table});
      PassDdl(sequence, record);
      return;
    }
    CheckNames(plan);
    if (plan.selected && plan.utf8_alias && Utf8IsUtf8mb4(plan))
    {
      statement.collations.utf8 = "utf8mb4";
      plan = Plan(statement);
    }
    if (plan.selected && plan.conditional)
    {
      statement.collations.columns = ColumnsIn(Snapshot(plan.database, plan.table));
      plan = Plan(statement);
    }
    if (plan.selected && plan.operation == "ALTER" && !Snapshot(plan.database, plan.table).empty() &&
        !Sql("SELECT 1 FROM " + Quote(plan.database) + "." + Quote(plan.table) + " LIMIT 1", 1).empty())
      CheckGenerated({plan.database, plan.table});
    if (plan.selected && sets_mode && (statement.query.find_first_of("\\\"") != std::string::npos || (event.sql_mode & kOracleMode)))
      throw std::runtime_error("DT: SET STATEMENT sql_mode=... in front of " + plan.operation + " of " + plan.database + "." + plan.table +
                               ": the source read the statement in the mode that the session had before, which the log does not say, and "
                               "its text or types depend on it; take a new snapshot");
    CheckForeignKeysAt(plan, record.payload);
    if (plan.operation.size() > 9 && plan.operation.compare(plan.operation.size() - 9, 9, " DATABASE") == 0)
    {
      if (plan.needs_utf8mb4)
      {
        auto found = SourceCollations(plan, event);
        statement.collations.utf8mb4 = std::move(found.utf8mb4);
        statement.collations.utf8mb3 = std::move(found.utf8mb3);
        plan = Plan(statement);
      }
      Database(plan, event, record);
      return;
    }
    if (!plan.selected)
    {
      PassDdl(plan, record);
      return;
    }
    if (plan.operation == "ALTER")
      if (const auto *layout = layouts.Find({plan.database, plan.table}))
      {
        statement.collations.table = layout->collation;
        statement.collations.partition_columns = std::max<size_t>(1, layout->partitions.columns.size());
        plan = Plan(statement);
      }
    CheckBacklog(plan);
    if (plan.implicit_timestamp && plan.operation == "ALTER")
    {
      const std::string probe = ServiceTable(DDL_PROBE), drop = "DROP TABLE IF EXISTS " + probe;
      Sql(drop);
      CreateProbe(LastCell(Snapshot(plan.database, plan.table)));
      InContext(statement, "ALTER TABLE " + probe + plan.body + ", ALGORITHM=COPY", plan.database + "." + plan.table);
      for (const auto &row : Types(DDL_PROBE))
        if (row[1].rfind("timestamp", 0) == 0)
        {
          statement.collations.first_timestamp = row[0];
          break;
        }
      Sql(drop);
      plan = Plan(statement);
    }
    if (plan.needs_utf8mb4 || plan.needs_table)
    {
      auto found = SourceCollations(plan, event);
      if (!found.table.empty()) statement.collations.table = std::move(found.table);
      statement.collations.utf8mb4 = std::move(found.utf8mb4);
      statement.collations.utf8mb3 = std::move(found.utf8mb3);
      plan = Plan(statement);
    }
    if (plan.operation == "DROP" && plan.dropped.size() > 1) statement.options |= kIfExists;
    if ((!plan.dropped.empty() || plan.operation == "RENAME") && SeparateSequences(statement, plan))
    {
      PassDdl(plan, record);
      return;
    }
    const bool may_miss = plan.if_exists || (statement.options & kIfExists);
    if (plan.operation == "RENAME" && may_miss && DropMissingRenames(statement, plan))
    {
      if (statement.query.empty())
      {
        PassDdl({}, record);
        return;
      }
      statement.collations.utf8_names = true;
      statement.collations.sql_mode |= kNoBackslashEscapes;
      plan = Plan(statement);
    }
    if (!plan.swap_moves.empty())
    {
      Swap(statement, plan, record);
      return;
    }
    const auto before = Snapshot(plan.database, plan.table);
    const auto before_new = Snapshot(plan.new_database, plan.new_table);
    if (plan.operation == "ALTER" && may_miss && before.empty())
    {
      PassDdl({}, record);
      return;
    }
    if (plan.operation != "CREATE" && plan.operation != "DROP")
      Require(!before.empty(), "DDL target table is missing");
    Require(before_new.empty(), "DDL destination already exists");
    if (plan.operation == "CREATE" && plan.if_exists && !filled && layouts.IsSequence({plan.database, plan.table}))
    {
      PassDdl({}, record);
      return;
    }
    if (plan.operation == "CREATE" && plan.if_exists && !filled && !before.empty())
    {
      plan.existed = true;
      plan.add_keys.clear();
    }
    if (plan.dropped.size() > 1 && !may_miss)
      for (const auto &table : plan.dropped)
        Require(!Transferred(table) || !Snapshot(table.database, table.table).empty(), "DDL target table is missing");
    if (!plan.like.table.empty() && Snapshot(plan.like.database, plan.like.table).empty())
      throw std::runtime_error("DT: " + plan.database + "." + plan.table + " was created LIKE " + plan.like.database + "." +
                               plan.like.table + ", which the target does not have; take a new snapshot");
    if (!plan.needs_empty.empty() &&
        !Sql("SELECT 1 FROM " + Quote(plan.database) + "." + Quote(plan.table) + " LIMIT 1", 1).empty())
      throw std::runtime_error("DT: cannot repeat " + plan.operation + " of " + plan.database + "." + plan.table + ": " +
                               plan.needs_empty + "; take a new snapshot");
    if (DropPartitions(plan, record)) return;
    bool timestamps = false;
    Prepare(statement, plan, before, &timestamps);
    if (!plan.partitions.parts.empty())
    {
      UseTimeZone(statement, plan, timestamps);
      ResolvePartitions(statement, plan);
    }
    if (plan.nothing)
    {
      PassDdl(plan, record);
      NoteSkipped("ALTER TABLE " + plan.database + "." + plan.table + " (nothing to change on the target)", record, false);
      return;
    }
    if (plan.operation == "ALTER" || plan.operation == "CREATE") UseTimeZone(statement, plan, timestamps);
    if (filled)
    {
      if (!before.empty() && !plan.replace && LooksApplied(statement, plan, {}, before))
      {
        FollowFilled(plan);
        return;
      }
      InContext(statement, plan.sql, plan.database + "." + plan.table);
      FollowFilled(plan);
      return;
    }
    const auto journal = Journal(statement);
    ClearMarker();
    InsertJournal(journal, record, before, before_new);
    ExecuteDdl(statement, plan, record, MarkerText(record, journal, before, before_new));
  }
  void DescribeNative(const std::string &db, const std::string &table)
  {
    const auto known = described.find({db, table});
    if (known != described.end())
    {
      native.Describe(known->second);
      return;
    }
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
    described.emplace(TableKey{db, table}, meta);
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
  void FinishWindow()
  {
    window_end = 0;
    Settle();
    layouts.Finish();
    for (const auto &source : layouts.TakeExpected())
      if (const auto difference = Difference(source.first, source.second); !difference.empty()) throw std::runtime_error("DT: " + difference);
    rewrites.clear();
    Sql("BEGIN");
    SaveLayouts();
    Commit();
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
    open_bytes += StagedBytes(inflight_total, inflight_rows.changes);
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
      const bool all = native.Prepare(effects, static_cast<unsigned char>(format[format.size() - 5]) == 1,
                                      inflight_native, reason);
      ++(all ? native_batches : native_fallbacks);
    }
    for (size_t i = 0; i < effects.size(); ++i)
      CheckStatements(effects[i].statements, inflight_native.data() + inflight_offsets[i]);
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
              for (const auto &part : Parts(statement, format, budget))
              {
                if (part.size() > budget - std::min<uint64_t>(budget, chunk.size()))
                {
                  if (!chunk.empty()) link.SendBinlog(chunk);
                  chunk.clear();
                }
                chunk += part;
              }
            }
          if (!chunk.empty()) link.SendBinlog(chunk);
          link.Sql("COMMIT");
        });
    }
    staged = inflight_target;
  }
  void RememberLog(const SpoolRecord &record)
  {
    if (record.source_file == log_file || record.payload.size() < 19 || record.payload[4] != 15 ||
        record.payload.size() == EventLength(record.payload.data() + 9)) return;
    const uint32_t created = EventLength(record.payload.data());
    if (!created) return;
    Sql("BEGIN");
    SaveLog(record.source_file, created);
    Commit();
    log_file = record.source_file;
    log_created = created;
  }
  std::vector<ParentChange> Parents(Effects &effect, const std::string &payload)
  {
    std::vector<ParentChange> parents;
    if (!cascades.Empty() && !effect.rollback && other_engine)
    {
      bool forgotten = false;
      for (const auto &table : effect.tables) forgotten |= cascades.Forget(table);
      if (forgotten)
      {
        if (!inside_transaction) Sql("BEGIN");
        SaveForeignKeys();
        if (!inside_transaction) Commit();
      }
    }
    else if (!cascades.Empty() && !effect.rollback)
    {
      for (const auto &table : effect.tables)
        if (const auto *layout = layouts.Find(table); layout && layout->versioned && cascades.IsParent(table))
          throw std::runtime_error("DT foreign keys: " + table.database + "." + table.table + " is WITH SYSTEM VERSIONING and has "
                                   "cascading foreign keys, whose changes cannot be repeated; leave such tables out");
      Duration duration{timings.decode_us};
      for (auto &change : ParentChanges(payload, cascades, selection.get(),
                                        [this](const TableKey &table) { return Precisions(table); }, uncertain_parent))
      {
        const auto *layout = layouts.Find(change.table);
        if (cascades.Relevant(change) && !(layout && !layout->partitions.method.empty())) parents.push_back(std::move(change));
      }
    }
    if (parents.empty())
      effect.statements.erase(std::remove(effect.statements.begin(), effect.statements.end(), std::string()),
                              effect.statements.end());
    return parents;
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
          CheckNames(table);
          Validate(table.database, table.table, !finds_equal_rows);
          CheckGenerated(table);
          if (!CheckColumns(table, payload))
          {
            if (native_on && !native.Known(table.database, table.table)) DescribeNative(table.database, table.table);
            continue;
          }
          validated.insert(std::move(key));
        }
        found = checked.emplace(table, false).first;
      }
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
  void FlushRows()
  {
    if (std::exchange(rows_sent, false)) Sql(std::string("DELETE FROM ") + KEYS + " WHERE `stream`=X''");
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
    }
  };
  static std::vector<std::string> Parts(const std::string &statement, const std::string &format, uint64_t limit)
  {
    if (statement.size() <= limit) return {statement};
    std::vector<std::string> parts;
    StatementSplitter splitter(ChecksumsOn(format), limit, [&](std::string part) { parts.push_back(std::move(part)); });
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
  void RunEffect(const Effects &effect, std::vector<ParentChange> &changes, std::string &chunk, uint64_t budget,
                 std::optional<ParentChange> &pending)
  {
    Repeat repeat(*this);
    size_t applied = 0;
    constexpr uint64_t searched_bytes = 8192;
    const bool keyless_rows = AnyKeyless(effect);
    if (pending && cascades.Reaches(pending->table, effect.tables)) RunCascade(pending, chunk);
    auto change = changes.begin();
    auto cascade = [&] {
      for (; change != changes.end() && change->statements == applied; ++change)
      {
        const bool joins = !change->update && cascades.OnlyDeletes(change->table) && !cascades.Reaches(change->table, effect.tables);
        if (joins && pending && pending->table.database == change->table.database && pending->table.table == change->table.table &&
            pending->columns == change->columns)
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
    cascade();
    for (const auto &statement : effect.statements)
    {
      timings.staged_statement_bytes+= statement.size();
      const auto events = keyless_rows ? Events(statement) : std::vector<std::string>();
      const bool searches = std::any_of(events.begin(), events.end(), [](const std::string &event) {
        const unsigned type = static_cast<unsigned char>(event[4]);
        return type == 24 || type == 25 || type == 31 || type == 32;
      });
      const uint64_t limit = searches ? std::min(budget, searched_bytes) : budget;
      for (const auto &part : Parts(statement, effect.format, limit))
      {
        if (part.size() > limit - std::min<uint64_t>(limit, chunk.size()))
        {
          if (!chunk.empty()) Binlog(chunk);
          chunk.clear();
        }
        chunk += part;
      }
      ++applied;
      cascade();
    }
    Require(change == changes.end(), "a cascade does not match the row statements");
  }
  void ApplyBig(const SpoolRecord &record, const BigTransaction &big, std::optional<uint32_t> ending)
  {
    constexpr uint64_t part_bytes = 32 << 20;
    const uint64_t budget = ((packet - 16) / 4) * 3;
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
    const bool rolled_back = !last.empty() && DecodeEffects(format + last, database, selection.get()).rollback;
    bool started = false, seen = false;
    RowCounts rows;
    struct Inside
    {
      bool &value;
      ~Inside() { value = false; }
    } inside{inside_transaction};
    const auto begin = [&] {
      if (started) return;
      started = true;
      CompactPosition(position_writes);
      Binlog(format);
      Sql("BEGIN");
      inside_transaction = true;
    };
    StatementSplitter splitter(ChecksumsOn(format), part_bytes, [&](std::string part) {
      CheckActive();
      const std::string payload = format + part;
      auto effect = DecodeEffects(payload, database, selection.get());
      if (effect.statements.empty()) return;
      begin();
      AddRows(rows, effect.rows);
      RewriteText(effect);
      auto parents = Parents(effect, payload);
      CheckTables(effect, payload);
      tables = TableNames({effect}, 0, 1);
      std::optional<ParentChange> pending;
      RunEffect(effect, parents, chunk, budget, pending);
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
      else if (type == 2 && event != last)
      {
        auto text = QueryText(event, ChecksumsOn(format));
        for (char &c : text) if (c >= 'a' && c <= 'z') c -= 'a' - 'A';
        if (text == "BEGIN" || text == "COMMIT") continue;
        if (seen || last.empty())
          throw std::runtime_error("DT: a transaction of the source mixes rows and statements in its log; use binlog_format=ROW there "
                                   "and take a new snapshot");
        const auto effect = DecodeEffects(format + identifier + std::string(event) + last, database, selection.get());
        Ddl(record, effect.ddl, true);
        if (checkpoint.sequence == record.sequence)
        {
          RemoveBigTransaction(ddl_directory.fd, big.file);
          return;
        }
      }
      else if (type != 2 && type != 15 && type != 16 && type != 29 && type != 160 && type != 162)
        throw std::runtime_error("DT: unsupported event type " + std::to_string(type) + " in a big transaction");
      seen |= type == 19;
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
    if (ending) CheckSourceTables();
  }
  std::function<bool()> active = [] { return true; };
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
    bool cascading = false;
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
      other_engine = OtherEngine(record.payload);
      if (identified && layouts.Pending() && !layouts.Backlog(domain, sequence))
      {
        if (end != begin) break;
        FinishWindow();
      }
      backlog = identified && layouts.Backlog(domain, sequence);
      if (identified && layouts.Ends(domain, sequence)) window_end = record.sequence;
      if (identified && source_tables.Before(domain, sequence))
      {
        if (end != begin) break;
        Settle();
        source_tables.Reach(domain);
        StoreSourceTables();
        CheckSourceTables();
      }
      const bool ends = identified && source_tables.Ends(domain, sequence);
      uncertain_parent = source_tables.MayHaveLaterDdl(domain, sequence);
      if (const auto big = FindBigTransaction(record.payload))
      {
        if (end != begin) break;
        if (identified) source_tables.Enter(domain);
        ApplyBig(record, *big, ends ? std::optional<uint32_t>(domain) : std::nullopt);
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
        if (identified) source_tables.Enter(domain);
        if (ends)
        {
          source_tables.Announce(domain);
          StoreSourceTables();
        }
        const bool filled = !effect.statements.empty();
        Ddl(record, effect.ddl, filled);
        CheckSourceTables();
        if (!filled)
        {
          checkpoint = {record.sequence, record.source_file, record.source_position};
          staged = checkpoint;
          return end + 1;
        }
      }
      RewriteText(effect);
      auto parents = Parents(effect, *payload);
      const bool checks = ends && source_tables.Unchecked();
      const bool alone = checks || !parents.empty() || AnyKeyless(effect);
      if (staging && !effects.empty() && cascading != alone) break;
      auto key = FormatKey(effect.format);
      if (!effects.empty() && key != format) break;
      if (!effect.rollback) AddRows(rows, effect.rows);
      format = std::move(key);
      cascading |= alone;
      changes.push_back(std::move(parents));
      CheckTables(effect, *payload);
      effects.push_back(std::move(effect));
      next = record.sequence;
      if (checks)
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
      return end;
    }
    CompactPosition(position_writes);
    tables = TableNames(effects, 0, effects.size());
    Binlog(effects.front().format);
    Sql("BEGIN");
    std::string chunk;
    const uint64_t budget = ((packet - 16) / 4) * 3;
    std::optional<ParentChange> pending;
    for (size_t i = 0; i < effects.size(); ++i) RunEffect(effects[i], changes[i], chunk, budget, pending);
    RunCascade(pending, chunk);
    if (!chunk.empty()) Binlog(chunk);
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
    if (ending) CheckSourceTables();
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
void Applier::UseSourceQuery(SourceQuery query) { impl_->source_query = std::move(query); }
void Applier::UseForeignKeys(bool enabled, bool folded) { impl_->UseForeignKeys(enabled, folded); }
const char *Applier::CascadeState() const
{
  if (!impl_->cascades_on) return "OFF";
  if (!impl_->foreign_keys_known) return "UNKNOWN";
  return impl_->cascades_since ? "PARTIAL" : "COMPLETE";
}
std::pair<std::string, uint32_t> Applier::SourceLog() const { return {impl_->log_file, impl_->log_created}; }
void Applier::WhileActive(std::function<bool()> active) { impl_->active = std::move(active); }
bool Applier::NeedsForeignKeys() const { return !impl_->foreign_keys_known || !impl_->layouts_known; }
void Applier::PrepareSourceState() { impl_->PrepareSourceState(); }
std::vector<TableKey> Applier::TransferredTables() { return impl_->TransferredTables(); }
void Applier::AdoptForeignKeys(SourceSchema schema, const std::pair<std::string, uint32_t> &log)
{
  impl_->AdoptSource(std::move(schema), log);
}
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
  try
  {
    impl_->Settle();
    if (impl_->window_end && impl_->checkpoint.sequence >= impl_->window_end && impl_->layouts.Pending()) impl_->FinishWindow();
  }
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
    impl_->CheckSourceTables();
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
