#pragma once

#include "table_filter.h"

#include <cstddef>
#include <string>
#include <utility>
#include <vector>

namespace myduck::cdc
{

struct DdlPlan
{
  std::string sql;
  std::string operation;
  std::string table;
  std::string new_table;
  std::string database;
  std::string new_database;
  bool selected = true;
  std::vector<std::pair<TableKey, TableKey>> renames;
};

size_t SkipComment(const std::string &query, size_t offset);

DdlPlan PlanDdl(const std::string &query, const std::string &default_database,
                const std::string &allowed_database, bool utf8_names = false);
DdlPlan PlanFilteredDdl(const std::string &query, const std::string &default_database,
                        const TableSelection &selection, bool utf8_names = false);

}
