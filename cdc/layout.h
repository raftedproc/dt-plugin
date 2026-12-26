#pragma once

#include "ddl.h"
#include "table_filter.h"

#include <cstdint>
#include <functional>
#include <map>
#include <set>
#include <string>
#include <utility>
#include <vector>

namespace myduck::cdc
{

bool Utf8Charset(const std::string &charset);
std::string CollationCharset(const std::string &collation);

struct TableLayout
{
  static constexpr const char *kOtherLength = "*";
  std::string collation;
  std::map<std::string, std::string> charsets;

  DdlPartitions partitions;
  bool versioned = false;
  std::string row_end;
  std::set<std::string> compressed;

  bool Ordinary() const
  {
    return collation.empty() && charsets.empty() && partitions.method.empty() && !versioned && compressed.empty();
  }
  bool PartitionRows(const DdlPlan &plan, std::string &condition) const;
};

class Layouts
{
public:
  using TextColumns = std::function<std::vector<std::string>(const TableKey &)>;

  explicit Layouts(bool folded = false) : folded_(folded) {}
  static Layouts Load(const std::string &stored, bool folded);
  std::string Store() const;

  const TableLayout *Find(const TableKey &table) const;
  void Set(const TableKey &table, TableLayout layout);
  bool IsSequence(const TableKey &table) const { return sequences_.count(Key(table)) != 0; }
  void AddSequence(const TableKey &table) { sequences_.insert(Key(table)); }
  const std::string *Database(const std::string &name) const;
  void SetDatabase(const std::string &name, const std::string &collation);
  void ForgetDatabase(const std::string &name);
  bool Follow(const DdlPlan &plan, bool exists, const TextColumns &text_columns);

  void ReadAt(const std::string &position);
  bool Backlog(uint32_t domain, uint64_t sequence) const;
  bool Pending() const { return !final_.empty(); }
  bool Ends(uint32_t domain, uint64_t sequence) const { return Pending() && last_.size() == 1 && last_.count(domain) && last_.at(domain) == sequence; }
  using Columns = std::pair<TableKey, std::vector<std::string>>;
  void Expect(Columns columns) { expected_.push_back(std::move(columns)); }
  std::vector<Columns> TakeExpected() { return std::exchange(expected_, {}); }
  void Finish();
  bool CreatedIn(const std::string &database) const
  {
    for (const auto &table : created_) if (table.first == (folded_ ? FoldName(database) : database)) return true;
    return false;
  }
  bool Guessed(const TableKey &table) const { return guessed_.count(Key(table)) != 0; }
  bool Certain(const TableKey &table, bool backlog) const { return !backlog || created_.count(Key(table)); }

private:
  using Id = std::pair<std::string, std::string>;
  Id Key(const TableKey &table) const;

  std::map<Id, TableLayout> tables_;
  std::map<std::string, std::string> databases_;
  std::set<Id> sequences_;
  std::map<uint32_t, uint64_t> last_;
  std::set<Id> created_, guessed_;
  std::string final_;
  std::vector<Columns> expected_;
  bool folded_ = false;
};

}
