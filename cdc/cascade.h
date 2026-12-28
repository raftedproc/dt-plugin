#pragma once

#include "events.h"

#include <cstdint>
#include <functional>
#include <map>
#include <set>
#include <stdexcept>
#include <string>
#include <vector>

namespace myduck::cdc
{
class SourceSilent : public std::runtime_error
{
public:
  using std::runtime_error::runtime_error;
};

struct DdlPlan;

inline const std::string kTextComparison =
    "CASE WHEN COLLATION_NAME RLIKE '^(utf8|utf8mb3|utf8mb4|ascii)_"
    "(general|general_mysql500|unicode|unicode_520|uca1400_ai|uca1400_as)_ci$' THEN 'ci' "
    "WHEN COLLATION_NAME RLIKE '^(utf8|utf8mb3|utf8mb4|ascii)_(bin|uca1400_a[is]_cs)$' THEN 'cs' ELSE '' END";

struct ReferencedColumn
{
  std::string name;
  std::string type;
  std::string comparison;
  uint64_t ordinal = 0;
};

struct ForeignKey
{
  TableKey child;
  TableKey parent;
  std::string name;
  std::string on_delete;
  std::string on_update;
  std::vector<std::string> columns;
  std::vector<ReferencedColumn> referenced;
  uint64_t parent_columns = 0;
  bool absent = false;
};

struct SourceSchema
{
  std::vector<ForeignKey> keys;
  std::vector<TableKey> denied;
  std::string start;
  std::string position;
};

class SourceTables
{
public:
  static constexpr const char *kUnknown = "?";

  SourceTables() = default;
  SourceTables(std::string start, std::string position, const std::vector<TableKey> &missing, bool folded);
  static SourceTables Load(const std::string &stored, bool folded);
  std::string Store() const;

  uint64_t Last(uint32_t domain) const;
  bool Before(uint32_t domain, uint64_t sequence) const;
  bool Ends(uint32_t domain, uint64_t sequence) const;
  bool MayHaveLaterDdl(uint32_t domain, uint64_t sequence) const;
  void Announce(uint32_t domain) { ending_ = std::to_string(domain); }
  bool Announced() const { return !ending_.empty(); }
  void Reach(uint32_t domain);
  void ReachAnnounced();
  bool Follow(const DdlPlan &plan);
  void Check() const;
  bool Waiting() const { return !Settled(); }

private:
  using Id = std::pair<std::string, std::string>;
  Id Key(const TableKey &table) const;
  bool Settled() const { return waiting_.empty() || (!start_known_ && reached_); }

  std::map<uint32_t, uint64_t> last_;
  std::set<uint32_t> waiting_;
  bool start_known_ = true, reached_ = false;
  std::string ending_;
  std::set<Id> missing_, created_;
  bool folded_ = false;
};

class Cascades : public ParentTables
{
public:
  using Selected = std::function<bool(const TableKey &)>;

  struct Target
  {
    virtual ~Target() = default;
    virtual std::vector<std::vector<std::string>> Read(const std::string &query, unsigned fields) = 0;
    virtual void Run(const std::string &statement) = 0;
  };

  Cascades() = default;
  Cascades(std::vector<ForeignKey> keys, bool folded, Selected selected);
  static Cascades Load(const std::string &stored, bool folded, Selected selected);
  std::string Store() const;

  bool Empty() const { return keys_.empty(); }
  size_t Size() const { return keys_.size(); }
  std::vector<TableKey> Children() const;
  std::vector<TableKey> SelectedParents() const;
  bool Unsettled(const DdlPlan &plan) const;
  bool IsParent(const TableKey &table) const;
  bool ActsOn(const TableKey &child) const;
  bool Involves(const TableKey &table) const;
  const std::vector<size_t> *Columns(const TableKey &table, uint64_t count) const override;

  bool Relevant(const ParentChange &change) const;
  bool OnlyDeletes(const TableKey &parent) const;
  bool Reaches(const TableKey &parent, const std::vector<TableKey> &tables) const;
  void Replay(const ParentChange &change, Target &target) const;

  bool Follow(const DdlPlan &plan);
  void CheckCollations(const TableKey &child, const std::vector<ReferencedColumn> &columns);
  void Describe(const TableKey &parent, const std::vector<ReferencedColumn> &columns);

private:
  using Id = std::pair<std::string, std::string>;
  struct Watched
  {
    uint64_t count = 0;
    std::vector<size_t> columns;
  };

  Id Key(const TableKey &table) const;
  bool Same(const TableKey &a, const TableKey &b) const { return Key(a) == Key(b); }
  void Index();
  using Row = std::vector<std::string>;

  enum class Found { Null, Value, Unknown };
  Found Literals(const ForeignKey &key, const ParentChange &change, const std::vector<ParentValue> &values,
                 Row &row, std::string &reason) const;
  void Refuse(const ForeignKey &key, const std::string &reason, Target &target) const;
  struct Move
  {
    Row before, after;
    bool assigned;
  };
  void Update(const ForeignKey &key, const std::vector<Move> &moves, const std::vector<TableKey> &written,
              Target &target) const;
  bool InPrimaryKey(const ForeignKey &key, Target &target) const;
  std::string Named(const char *column, const std::string &value) const;
  using Visited = std::set<std::pair<const ForeignKey *, Row>>;
  void Delete(const ForeignKey &key, const std::vector<Row> &rows, const std::vector<TableKey> &written,
              unsigned depth, Visited &visited, Target &target) const;
  std::string KeepTimes(const TableKey &table, Target &target) const;
  bool Spreads(const ForeignKey &key, bool erase) const;
  void CheckReferences(const ForeignKey &key) const;
  void CheckWritten(const ForeignKey &key, const std::vector<TableKey> &written) const;

  std::vector<ForeignKey> keys_;
  std::map<Id, Watched> watched_;
  mutable std::map<Id, std::string> times_;
  mutable std::map<Id, std::vector<std::string>> primary_;
  bool folded_ = false;
  Selected selected_;
};

}
