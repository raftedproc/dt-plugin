#pragma once

#include "table_filter.h"

#include <cstddef>
#include <cstdint>
#include <string>
#include <utility>
#include <vector>

namespace myduck::cdc
{

struct DdlPlan
{
  std::string sql;
  std::string body;
  std::string operation;
  std::string table;
  std::string new_table;
  std::string database;
  std::string new_database;
  bool selected = true;
  bool nothing = false;
  bool replace = false;
  bool if_exists = false;
  bool times = false;
  bool session_default = false;
  bool in_place = false;
  bool renames_columns = false;
  bool drops_keys = false;
  bool needs_database_collation = false;
  bool needs_utf8mb4_collation = false;
  TableKey like;
  std::vector<TableKey> dropped;
  std::vector<std::pair<TableKey, TableKey>> renames;
  std::vector<TableKey> excluded_dropped;
  std::vector<std::pair<TableKey, TableKey>> excluded_renames;
};

constexpr uint64_t kNoBackslashEscapes = uint64_t(1) << 20;

struct DdlSource
{
  bool utf8_names = false;
  bool folded = false;
  uint64_t sql_mode = kNoBackslashEscapes;
  std::string database_collation = {};
  std::string utf8mb4_collation = {};
  bool explicit_timestamp = true;
};

size_t SkipComment(const std::string &query, size_t offset);

DdlPlan PlanDdl(const std::string &query, const std::string &default_database,
                const std::string &allowed_database, const DdlSource &source = {});
DdlPlan PlanFilteredDdl(const std::string &query, const std::string &default_database,
                        const TableSelection &selection, const DdlSource &source = {});

}
