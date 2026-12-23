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
  std::string journal;
  std::string operation;
  std::string body;
  bool text = false;
  bool needs_utf8mb4 = false;
  bool needs_table = false;
  std::string table;
  std::string new_table;
  std::string database;
  std::string new_database;
  bool selected = true;
  bool replace = false;
  bool converts = false;
  bool adds = false;
  bool backlog = false;
  uint32_t timestamp = 0;
  bool keeps_parent = false;
  bool literal_timestamp = false;
  bool nothing = false;
  bool if_exists = false;
  bool existed = false;
  bool references = false;
  std::vector<std::pair<std::string, std::string>> texts;
  bool conditional = false, default_collation = false;
  bool engine_without_keys = false, engine_named = false;
  bool utf8_alias = false, utf8_table = false;
  std::vector<std::string> utf8_columns;
  std::vector<std::string> binary;
  std::vector<std::string> dropped_columns;
  struct Limit
  {
    std::string column;
    uint64_t size = 0;
    bool letters = false;
  };
  std::vector<Limit> shortened;
  std::vector<std::string> before;
  std::string collation;
  std::string convert_charset;
  bool implicit_timestamp = false;
  std::string needs_empty;
  int versioning = 0;
  std::string row_start, row_end;
  std::vector<std::string> compressed;
  std::vector<TableKey> new_sequences, dropped_sequences;
  std::vector<std::pair<TableKey, TableKey>> renamed_sequences;
  std::string partition_change;
  DdlPartitions partitions;
  std::vector<std::string> partition_names;
  bool missing_partitions = false;
  TableKey like;
  std::vector<TableKey> dropped;
  std::vector<DdlForeignKey> add_keys;
  std::vector<std::string> drop_keys;
  std::vector<std::string> dropped_indexes;
  std::vector<std::pair<std::string, std::string>> changed;
  std::vector<std::pair<TableKey, TableKey>> renames;
  std::vector<TableKey> swap_tables;
  std::vector<std::pair<size_t, size_t>> swap_moves;
};

struct DdlCollations
{
  std::string table;
  std::string utf8mb4;
  bool utf8_names = false;
};

size_t SkipComment(const std::string &query, size_t offset);

DdlPlan PlanDdl(const std::string &query, const std::string &default_database,
                const std::string &allowed_database, bool folded = false,
                const DdlCollations &collations = {});
DdlPlan PlanFilteredDdl(const std::string &query, const std::string &default_database,
                        const TableSelection &selection, const DdlCollations &collations = {});

}
