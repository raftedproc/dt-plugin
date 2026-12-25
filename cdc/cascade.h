#pragma once

#include "events.h"

#include <cstdint>
#include <functional>
#include <map>
#include <optional>
#include <set>
#include <string>
#include <vector>

namespace myduck::cdc
{

struct DdlPlan;

inline const std::string kTextComparison =
    "CASE WHEN COLLATION_NAME RLIKE '^(utf8|utf8mb3|utf8mb4|ascii|latin1|latin2|cp125[0-7]|greek|koi8[ru])_"
    "(general|general_mysql500|unicode|unicode_520|uca1400_ai|uca1400_as|swedish|german1)_ci$' THEN 'ci' "
    "WHEN COLLATION_NAME RLIKE '^(utf8|utf8mb3|utf8mb4|ascii|latin1|latin2|cp125[0-7]|greek|koi8[ru])_"
    "(bin|uca1400_a[is]_cs)$' THEN 'cs' ELSE '' END";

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
};

struct SourceSchema
{
  std::vector<ForeignKey> keys;
  std::vector<TableKey> denied;
  std::vector<TableKey> visible;
  std::string start;
  std::string position;
  struct Table
  {
    TableKey name;
    std::string collation, definition;
    std::vector<std::string> columns, charsets;
    std::vector<std::vector<std::string>> uniques;
  };
  std::vector<Table> columns;
  std::vector<std::pair<std::string, std::string>> databases;
  std::vector<TableKey> sequences;
};

struct SourceColumn
{
  std::string type;
  std::string charset;
};

bool GeneratedName(const std::string &name);

class SourceTables
{
public:
  using Selected = std::function<bool(const TableKey &)>;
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
  void Enter(uint32_t domain) { current_ = domain; }
  void Reach(uint32_t domain);
  void ReachAnnounced();
  bool Follow(const DdlPlan &plan);
  void Check() const;
  using Columns = std::pair<TableKey, std::vector<std::string>>;
  void Expect(Columns columns) { expected_.push_back(std::move(columns)); }
  void ForgetExpected() { expected_.clear(); }
  bool Unchecked() const { return !missing_.empty() || !expected_.empty(); }
  const std::vector<Columns> &Expected() const
  {
    static const std::vector<Columns> none;
    return Settled() ? expected_ : none;
  }

private:
  using Id = std::pair<std::string, std::string>;
  Id Key(const TableKey &table) const;
  bool Settled() const { return waiting_.empty() || (!start_known_ && reached_); }

  std::map<uint32_t, uint64_t> last_;
  std::set<uint32_t> waiting_;
  bool start_known_ = true, reached_ = false;
  std::optional<uint32_t> current_;
  std::string ending_;
  std::set<Id> missing_, created_;
  std::vector<Columns> expected_;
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
  Cascades(std::vector<ForeignKey> keys, bool folded, Selected selected, bool complete = true);
  static Cascades Load(const std::string &stored, bool folded, Selected selected);
  std::string Store() const;

  bool Empty() const { return keys_.empty(); }
  size_t Size() const { return keys_.size(); }
  std::vector<TableKey> Children() const;
  std::vector<TableKey> SelectedParents() const;
  bool Unsettled(const DdlPlan &plan) const;
  bool IsParent(const TableKey &table) const;
  bool Forget(const TableKey &child);
  bool Named(const TableKey &child, const std::string &name) const;
  const std::vector<size_t> *Columns(const TableKey &table, uint64_t count, uint64_t hidden = 0) const override;

  bool Relevant(const ParentChange &change) const;
  bool KeepsReferenced(const TableKey &parent, const std::vector<ReferencedColumn> &columns);
  bool OnlyDeletes(const TableKey &parent) const;
  bool Reaches(const TableKey &parent, const std::vector<TableKey> &tables) const;
  void Replay(const ParentChange &change, Target &target) const;

  static bool Acts(const std::string &rule);
  bool Follow(const DdlPlan &plan);
  void Add(std::vector<ForeignKey> keys);
  void NameKeys(const TableKey &child, const std::function<std::string(const ForeignKey &)> &find);
  void CheckCollations(const TableKey &child, const std::vector<ReferencedColumn> &columns);
  std::vector<TableKey> Describe(const TableKey &parent, const std::vector<ReferencedColumn> &columns);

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

  bool Literals(const ForeignKey &key, const ParentChange &change, const std::vector<ParentValue> &values,
                Row &row) const;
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
  bool folded_ = false;
  Selected selected_;
};

}
