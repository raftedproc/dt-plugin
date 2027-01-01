#pragma once

#include "table_filter.h"

#include <bitset>
#include <cstdint>
#include <functional>
#include <map>
#include <memory>
#include <optional>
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
  unsigned client_collation= 0;
  uint64_t sql_mode= 0;
  uint32_t options= 1U << 24;
  uint32_t timestamp= 0;
  uint32_t microseconds= 0;
  std::string time_zone;
  std::optional<std::vector<std::pair<unsigned, unsigned>>> charset_collations= std::nullopt;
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
};

std::vector<uint8_t> ColumnTypes(const std::string &payload, const TableKey &table, uint32_t &written);

struct TextCoding
{
  std::function<std::string(std::string_view)> convert;
  std::bitset<128> plain;
};
struct ColumnRewrite
{
  uint8_t type= 0;
  std::string source_metadata;
  std::string metadata;
  unsigned length_bytes= 0;
  uint64_t longest= 0;
  TextCoding defined;
  std::function<const TextCoding &(unsigned)> logged;
};
struct TableRewrite
{
  bool skip= false;
  size_t columns= 0;
  uint64_t altered= 0;
  std::map<size_t, ColumnRewrite> changed;
};
std::string RewriteRows(const std::string &statement, const std::string &format,
                        const std::function<const TableRewrite *(const TableKey &)> &find);

class SavepointFilter
{
public:
  explicit SavepointFilter(std::function<bool()> rolled_back= {});
  ~SavepointFilter();
  bool Keep(std::string_view event, uint64_t &length);

private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};
bool DropRolledBack(const std::string &payload, std::string &kept);

class StatementSplitter
{
public:
  using Emit= std::function<void(std::string, bool)>;
  StatementSplitter(bool checksum, uint64_t limit, Emit emit) : checksum_(checksum), limit_(limit), emit_(std::move(emit)) {}
  void Add(std::string_view event);

private:
  void Flush(bool complete);
  const bool checksum_;
  const uint64_t limit_;
  const Emit emit_;
  std::string maps_, rows_;
  size_t last_row_= 0;
  bool complete_= true;
};
bool ChecksumsOn(const std::string &format);
std::string_view QueryText(std::string_view event, bool checksum);

struct ParentValue
{
  enum Kind { Null, Integer, Text, Date, Decimal, Unsupported };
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
  virtual const std::vector<size_t> *Columns(const TableKey &table, uint64_t count) const= 0;
};

std::vector<ParentChange> ParentChanges(const std::string &payload, const ParentTables &parents,
                                        const TableSelection *selection= nullptr,
                                        bool uncertain_parent= false,
                                        std::vector<TableKey> *transaction_written= nullptr);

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

constexpr uint32_t kIntegerColumn= 0x80000000u, kCharColumn= 0x40000000u, kVarcharColumn= 0x20000000u,
                   kTextColumn= 0x10000000u, kUnsignedColumn= 0x100u;

uint32_t FittedColumn(std::string_view type, uint64_t octets, bool is_unsigned);

std::string FitRows(const std::string &statement, const std::string &format,
                    const std::function<const std::vector<uint32_t> *(const TableKey &)> &columns);

RowCounts CountRows(const std::string &payload, const TableSelection *selection= nullptr);

}
}
