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
