#pragma once

#include "table_filter.h"

#include <cstdint>
#include <optional>
#include <string>
#include <vector>

namespace myduck::cdc
{

struct SkippedDdl
{
  std::string what;
  bool changes_queries = false;
  std::vector<TableKey> tables;
};

std::optional<SkippedDdl> SkipDdl(const std::string &query, const std::string &default_database,
                                  bool utf8_names = false, uint64_t sql_mode = 0);

}
