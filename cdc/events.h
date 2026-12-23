#pragma once

#include "table_filter.h"

#include <cstdint>
#include <functional>
#include <map>
#include <memory>
#include <string>
#include <string_view>
#include <vector>

namespace myduck
{
namespace cdc
{

uint32_t EventLength(const char *p);
std::vector<std::string> Events(const std::string &payload);
std::string FormatKey(const std::string &format);
std::string Base64(const std::string &bytes);

struct QueryEvent
{
  std::string database;
  std::string query;
  unsigned utf8mb4_collation= 45;
  unsigned client_collation= 0;
  unsigned server_collation= 0;
  unsigned utf8mb3_collation= 33;
  uint64_t sql_mode= 0;
  uint32_t options= 0;
  uint32_t timestamp= 0;
  uint32_t microseconds= 0;
  std::string time_zone;
};

struct RowCounts
{
  uint64_t images= 0;
  uint64_t changes= 0;
  uint64_t unknown= 0;
};

struct Effects
{
  std::string format;
  std::vector<std::string> statements;
  std::vector<TableKey> tables;
  QueryEvent ddl;
  RowCounts rows;
  bool rollback= false;
  bool transaction_end= false;
  bool filled_table= false;
};

struct ParentValue
{
  enum Kind { Null, Integer, Text, Unsupported };
  Kind kind= Null;
  std::string bytes;
};

struct ParentChange
{
  TableKey table;
  bool update= false;
  size_t statements= 0;
  std::vector<size_t> columns;
  std::vector<std::vector<ParentValue>> before;
  std::vector<std::vector<ParentValue>> after;
  std::shared_ptr<const std::vector<TableKey>> written;
};

struct ParentTables
{
  virtual ~ParentTables()= default;
  virtual const std::vector<size_t> *Columns(const TableKey &table, uint64_t count,
                                             uint64_t hidden= 0) const= 0;
};

std::vector<ParentChange> ParentChanges(const std::string &payload, const ParentTables &parents,
                                        const TableSelection *selection= nullptr);

enum class Period { None, Transactions, Times };
struct SourceColumns
{
  std::vector<uint8_t> types;
  Period period= Period::None;
  bool only_deletes= false;
};
SourceColumns ReadColumns(const std::string &payload, const TableKey &table);
struct ColumnRewrite
{
  bool drop= false;
  uint8_t type= 0;
  std::string metadata;
  unsigned length_bytes= 0;
  uint64_t longest= 0;
  std::function<std::string(std::string_view)> convert;
};
struct TableRewrite
{
  static constexpr size_t kNone= static_cast<size_t>(-1);
  bool skip= false;
  bool hidden_period= false;
  size_t columns= 0;
  std::map<size_t, ColumnRewrite> changed;
  size_t row_end= kNone;
};
std::string RewriteRows(const std::string &statement, const std::string &format,
                        const std::function<const TableRewrite *(const TableKey &)> &find);

bool DropRolledBack(const std::string &payload, std::string &kept);
bool TransactionId(const std::string &payload, uint32_t &domain, uint64_t &sequence);

class RowShapeCache
{
public:
  RowShapeCache();
  ~RowShapeCache();
  RowShapeCache(const RowShapeCache &)= delete;
  RowShapeCache &operator=(const RowShapeCache &)= delete;
  struct Impl;
  Impl &State() { return *impl_; }

private:
  std::unique_ptr<Impl> impl_;
};

Effects DecodeEffects(const std::string &payload, const std::string &legacy_database,
                      const TableSelection *selection= nullptr, RowShapeCache *shapes= nullptr);

RowCounts CountRows(const std::string &payload, const TableSelection *selection= nullptr);

}
}
