#pragma once

#include "names.h"
#include "table_filter.h"

#include <cstddef>
#include <cstdint>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

namespace myduck::cdc
{

struct DdlForeignKey
{
  std::string name;
  std::vector<std::string> columns, referenced;
  TableKey parent;
  std::string on_delete, on_update;
  bool unless_exists = false;
};

struct DdlPartitions
{
  using Values = std::vector<std::vector<std::string>>;
  std::string method, expression;
  std::vector<std::string> columns;
  std::vector<std::pair<std::string, Values>> parts;
  unsigned count = 0;
};

constexpr const char *kPrimaryKey = "\nPRIMARY";

struct VersionsByTransaction : std::runtime_error
{
  using std::runtime_error::runtime_error;
};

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

  bool DropsDatabase() const { return operation == "DROP DATABASE" || (operation == "CREATE DATABASE" && replace); }
  bool Drops(const TableKey &table, bool folded) const
  {
    return DropsDatabase() && (folded ? SameFolded(table.database, database) : table.database == database);
  }
};

constexpr uint64_t kNoBackslashEscapes = uint64_t(1) << 20;

struct DdlCollations
{
  std::string table;
  std::string utf8mb4;
  bool utf8_names = false;
  std::string utf8mb3 = {};
  uint64_t sql_mode = kNoBackslashEscapes;
  bool explicit_timestamp = true;
  std::string first_timestamp = {};
  size_t partition_columns = 1;
  std::string utf8 = "utf8mb3";
  std::vector<std::string> columns = {};
};

size_t SkipComment(const std::string &query, size_t offset);
std::string WithoutSetStatement(const std::string &query, bool *sets_mode = nullptr);

DdlPlan PlanDdl(const std::string &query, const std::string &default_database,
                const std::string &allowed_database, bool folded = false,
                const DdlCollations &collations = {});
DdlPlan PlanFilteredDdl(const std::string &query, const std::string &default_database,
                        const TableSelection &selection, const DdlCollations &collations = {});

}
