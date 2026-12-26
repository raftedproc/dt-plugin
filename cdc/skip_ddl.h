#pragma once

#include "table_filter.h"

#include <optional>
#include <string>
#include <vector>

namespace myduck::cdc
{

struct SkippedDdl
{
  std::string what;
  bool changes_queries = false;
  TableKey table;
  std::vector<std::string> dropped_indexes;
  std::vector<TableKey> new_sequences, dropped_sequences;
  bool replaces = false;
};

std::optional<SkippedDdl> SkipDdl(const std::string &query, const std::string &default_database,
                                  bool utf8_names = false);

}
