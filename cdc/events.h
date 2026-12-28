#pragma once

#include "table_filter.h"

#include <cstdint>
#include <memory>
#include <string>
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

bool DropRolledBack(const std::string &payload, std::string &kept);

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
                                        bool uncertain_parent= false);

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
