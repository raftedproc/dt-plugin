#pragma once

#include "table_filter.h"

#include <cstdint>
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
bool MysqlServerVersion(std::string_view version);
bool MysqlServer(std::string_view version, unsigned long capabilities);
bool MysqlFormat(std::string_view format);

struct QueryEvent
{
  std::string database;
  std::string query;
};

// What one spool record carries, counted while its row events are still in front of the decoder.
// images counts the row images the binlog holds - an UPDATE of a FULL image row carries two, the
// old one and the new one - and changes counts the logical changes, where the same UPDATE is one.
// An event whose row geometry the decoder cannot step over is counted in unknown and in neither
// of the other two: a guessed length would misplace every later row of the event, so the counter
// says "not measured" instead of inventing a number.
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

// The same counts DecodeEffects fills into Effects::rows, on their own: a payload is walked once
// over its table maps and row events, and a row image is stepped over with the column types of its
// table map. Exposed so that the cost of the pass can be measured against the decode it rides on.
RowCounts CountRows(const std::string &payload, const TableSelection *selection= nullptr);

}
}
