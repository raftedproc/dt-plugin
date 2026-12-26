#include "cascade.h"
#include "ddl.h"
#include "names.h"

#include <algorithm>
#include <limits>
#include <set>
#include <stdexcept>

namespace myduck::cdc
{
namespace
{
const std::string kGrant = "grant REFERENCES on its database to the source account";
constexpr unsigned kMaxDepth = 15;
constexpr size_t kKeysPerStatement = 256, kSingleKeysPerStatement = 4096;

std::string Name(const TableKey &table) { return table.database + "." + table.table; }

[[noreturn]] void Fail(const ForeignKey &key, const std::string &reason)
{
  throw std::runtime_error("DT foreign keys: cannot repeat the cascade of " + key.name.substr(0, key.name.find('\n')) + " on " +
                           Name(key.child) + ": " + reason);
}

std::string Quote(const std::string &name)
{
  if (name.empty() || name.find('\0') != std::string::npos)
    throw std::runtime_error("DT foreign keys: invalid identifier");
  std::string out = "`";
  for (char c : name) { out += c; if (c == '`') out += c; }
  return out + "`";
}

std::string Quote(const TableKey &table) { return Quote(table.database) + "." + Quote(table.table); }

void Put(std::string &out, const std::string &value) { out += std::to_string(value.size()) + ":" + value; }

class Cells
{
public:
  explicit Cells(const std::string &text) : text_(text) {}
  bool Done() const { return offset_ == text_.size(); }
  std::string Text()
  {
    const uint64_t length = Digits(':');
    if (length > text_.size() - offset_) Bad();
    auto value = text_.substr(offset_, length);
    offset_ += length;
    return value;
  }
  uint64_t Number()
  {
    const auto value = Text();
    Cells cells(value);
    const uint64_t number = cells.Digits('\0');
    return number;
  }

private:
  [[noreturn]] static void Bad() { throw std::runtime_error("DT foreign keys: damaged stored definition"); }
  uint64_t Digits(char end)
  {
    uint64_t value = 0;
    const size_t begin = offset_;
    while (offset_ < text_.size() && text_[offset_] >= '0' && text_[offset_] <= '9')
    {
      const unsigned digit = text_[offset_++] - '0';
      if (value > (std::numeric_limits<uint64_t>::max() - digit) / 10) Bad();
      value = value * 10 + digit;
    }
    if (offset_ == begin) Bad();
    if (end)
    {
      if (offset_ == text_.size() || text_[offset_] != end) Bad();
      ++offset_;
    }
    else if (offset_ != text_.size()) Bad();
    return value;
  }

  const std::string &text_;
  size_t offset_ = 0;
};

constexpr char kOtherName = '\n';
bool SameConstraint(const std::string &names, const std::string &name)
{
  for (size_t start = 0; start <= names.size();)
  {
    const size_t end = std::min(names.find(kOtherName, start), names.size());
    if (SameFolded(names.substr(start, end - start), name)) return true;
    start = end + 1;
  }
  return false;
}
void AddRenamed(std::string &names, const std::string &from, const std::string &to)
{
  const size_t last = names.rfind(kOtherName) + 1;
  const std::string name = names.substr(last), prefix = from + "_ibfk_";
  if (SameFolded(name.substr(0, prefix.size()), prefix)) names += kOtherName + to + "_ibfk_" + name.substr(prefix.size());
}
}
bool GeneratedName(const std::string &name)
{
  const auto part = name.rfind("_ibfk_");
  const auto digits = part == std::string::npos ? name : name.substr(part + 6);
  return !digits.empty() && digits.find_first_not_of("0123456789") == std::string::npos;
}
namespace
{

bool IsText(const ReferencedColumn &column)
{
  const auto type = FoldName(column.type);
  return (type.rfind("varchar", 0) == 0 || type.rfind("char", 0) == 0) && !column.comparison.empty();
}

bool IsInteger(const ReferencedColumn &column)
{
  const auto type = FoldName(column.type);
  for (const char *name : {"tinyint", "smallint", "mediumint", "int", "bigint"})
    if (type.rfind(name, 0) == 0) return true;
  return false;
}

std::string TextLiteral(const ForeignKey &key, const std::string &value)
{
  std::string out = "'";
  for (unsigned char c : value)
  {
    if (c < 32 || c > 126) Fail(key, "text keys are supported only with printable ASCII characters");
    out += char(c);
    if (c == '\'') out += '\'';
  }
  while (out.size() > 1 && out.back() == ' ') out.pop_back();
  return out + "'";
}

bool IsBytes(const ReferencedColumn &column)
{
  const auto type = FoldName(column.type);
  return type.rfind("binary(", 0) == 0 || type.rfind("varbinary(", 0) == 0;
}

std::string BytesLiteral(const ReferencedColumn &column, std::string value)
{
  static const char digits[] = "0123456789ABCDEF";
  const auto type = FoldName(column.type);
  if (type.rfind("binary(", 0) == 0) value.resize(std::max<size_t>(value.size(), std::stoul(type.substr(7))));
  std::string out = "X'";
  for (unsigned char c : value) { out += digits[c >> 4]; out += digits[c & 15]; }
  return out + "'";
}

std::string IntegerLiteral(const ForeignKey &key, const ReferencedColumn &column, const std::string &bytes)
{
  if (bytes.empty() || bytes.size() > 8) Fail(key, "malformed key value");
  uint64_t number = 0;
  for (size_t i = 0; i < bytes.size(); ++i) number |= uint64_t(static_cast<unsigned char>(bytes[i])) << (8 * i);
  if (FoldName(column.type).find("unsigned") != std::string::npos) return std::to_string(number);
  const unsigned bits = unsigned(bytes.size()) * 8;
  if (bits < 64 && (number >> (bits - 1)) & 1) number |= ~uint64_t(0) << bits;
  return std::to_string(static_cast<int64_t>(number));
}

std::string Match(const ForeignKey &key, const std::vector<std::string> &row)
{
  std::string out;
  for (size_t i = 0; i < key.columns.size(); ++i)
  {
    const auto column = Quote(key.columns[i]);
    out += (i ? " AND " : "") + (IsText(key.referenced[i]) ? "RTRIM(" + column + ")" : column) + "=" + row[i];
  }
  return out;
}

std::string Assign(const ForeignKey &key, const std::vector<std::string> *row)
{
  std::string out;
  for (size_t i = 0; i < key.columns.size(); ++i)
    out += (i ? ", " : "") + Quote(key.columns[i]) + "=" + (row ? (*row)[i] : "NULL");
  return out;
}

bool Any(Cascades::Target &target, const ForeignKey &key, const std::string &where)
{
  return !target.Read("SELECT 1 FROM " + Quote(key.child) + " WHERE " + where + " LIMIT 1", 1).empty();
}

void CheckText(const ForeignKey &key, Cascades::Target &target)
{
  for (size_t i = 0; i < key.columns.size(); ++i)
    if (IsText(key.referenced[i]) &&
        Any(target, key, "OCTET_LENGTH(" + Quote(key.columns[i]) + ")<>CHAR_LENGTH(" + Quote(key.columns[i]) + ")"))
      Fail(key, "text keys are supported only with printable ASCII characters");
}
}

bool Cascades::Acts(const std::string &rule) { return rule == "CASCADE" || rule == "SET NULL"; }

static std::map<uint32_t, uint64_t> Transactions(const std::string &position)
{
  std::map<uint32_t, uint64_t> out;
  const auto number = [](const std::string &text) {
    if (text.empty() || text.size() > 19 || text.find_first_not_of("0123456789") != std::string::npos)
      throw std::runtime_error("DT foreign keys: invalid position of the source");
    return std::stoull(text);
  };
  for (size_t offset = 0; offset < position.size();)
  {
    const size_t end = std::min(position.find(',', offset), position.size());
    const size_t first = position.find('-', offset);
    const size_t second = first == std::string::npos ? first : position.find('-', first + 1);
    if (second == std::string::npos || second > end)
      throw std::runtime_error("DT foreign keys: invalid position of the source");
    out[static_cast<uint32_t>(number(position.substr(offset, first - offset)))] =
        number(position.substr(second + 1, end - second - 1));
    offset = end + 1;
  }
  return out;
}

SourceTables::SourceTables(std::string start, std::string position, const std::vector<TableKey> &missing, bool folded)
    : last_(Transactions(position)), start_known_(start != kUnknown), folded_(folded)
{
  const auto applied = Transactions(start_known_ ? start : std::string());
  for (const auto &domain : last_)
  {
    const auto found = applied.find(domain.first);
    if (found == applied.end() || found->second < domain.second) waiting_.insert(domain.first);
  }
  for (const auto &table : missing) missing_.insert(Key(table));
}

SourceTables SourceTables::Load(const std::string &stored, bool folded)
{
  Cells cells(stored);
  SourceTables out;
  out.folded_ = folded;
  for (uint64_t count = cells.Number(); count; --count)
  {
    const auto domain = static_cast<uint32_t>(cells.Number());
    out.last_[domain] = cells.Number();
    if (cells.Number()) out.waiting_.insert(domain);
  }
  const auto start = cells.Number();
  out.start_known_ = start == 1;
  out.reached_ = start == 2;
  out.ending_ = cells.Text();
  for (auto *tables : {&out.missing_, &out.created_})
    for (uint64_t count = cells.Number(); count; --count)
    {
      auto database = cells.Text();
      tables->emplace(std::move(database), cells.Text());
    }
  for (uint64_t count = cells.Number(); count; --count)
  {
    Columns columns;
    columns.first.database = cells.Text();
    columns.first.table = cells.Text();
    for (uint64_t names = cells.Number(); names; --names) columns.second.push_back(cells.Text());
    out.expected_.push_back(std::move(columns));
  }
  if (!cells.Done()) throw std::runtime_error("DT foreign keys: damaged list of source tables");
  return out;
}

std::string SourceTables::Store() const
{
  std::string out;
  Put(out, std::to_string(last_.size()));
  for (const auto &domain : last_)
  {
    Put(out, std::to_string(domain.first));
    Put(out, std::to_string(domain.second));
    Put(out, waiting_.count(domain.first) ? "1" : "0");
  }
  Put(out, start_known_ ? "1" : reached_ ? "2" : "0");
  Put(out, ending_);
  for (const auto *tables : {&missing_, &created_})
  {
    Put(out, std::to_string(tables->size()));
    for (const auto &table : *tables)
    {
      Put(out, table.first);
      Put(out, table.second);
    }
  }
  Put(out, std::to_string(expected_.size()));
  for (const auto &columns : expected_)
  {
    Put(out, columns.first.database);
    Put(out, columns.first.table);
    Put(out, std::to_string(columns.second.size()));
    for (const auto &name : columns.second) Put(out, name);
  }
  return out;
}

SourceTables::Id SourceTables::Key(const TableKey &table) const
{
  return folded_ ? Id(FoldName(table.database), FoldName(table.table)) : Id(table.database, table.table);
}

uint64_t SourceTables::Last(uint32_t domain) const
{
  const auto found = last_.find(domain);
  return found == last_.end() ? 0 : found->second;
}

bool SourceTables::Before(uint32_t domain, uint64_t sequence) const
{
  return waiting_.count(domain) && sequence > Last(domain);
}

bool SourceTables::Ends(uint32_t domain, uint64_t sequence) const
{
  return waiting_.count(domain) && sequence == Last(domain);
}

bool SourceTables::MayHaveLaterDdl(uint32_t domain, uint64_t sequence) const
{
  return !waiting_.empty() && !(waiting_.size() == 1 && Ends(domain, sequence));
}

void SourceTables::Reach(uint32_t domain)
{
  waiting_.erase(domain);
  reached_ = true;
}

void SourceTables::ReachAnnounced()
{
  Reach(static_cast<uint32_t>(std::stoul(ending_)));
  ending_.clear();
}

bool SourceTables::Follow(const DdlPlan &plan)
{
  if (waiting_.empty() || (current_ && !waiting_.count(*current_))) return false;
  const auto before = Store();
  if (plan.DropsDatabase())
    for (auto table = created_.begin(); table != created_.end();)
      table = plan.Drops({table->first, table->second}, folded_) ? created_.erase(table) : std::next(table);
  if (plan.operation == "CREATE" && plan.selected)
  {
    missing_.erase(Key({plan.database, plan.table}));
    created_.insert(Key({plan.database, plan.table}));
  }
  for (const auto &table : plan.dropped) created_.erase(Key(table));
  for (const auto &rename : plan.renames)
  {
    const bool created = created_.erase(Key(rename.first)) != 0;
    if (created) created_.insert(Key(rename.second));
    if (missing_.erase(Key(rename.second)) && !created)
      throw std::runtime_error("DT foreign keys: " + Name(rename.second) + " got its name before the foreign keys were "
                               "read, so cascades before that cannot be repeated correctly; take a new snapshot");
  }
  return Store() != before;
}

void SourceTables::Check() const
{
  if (!Settled()) return;
  if (!missing_.empty())
    throw std::runtime_error("DT foreign keys: " + missing_.begin()->first + "." + missing_.begin()->second + " has a cascading "
                             "foreign key on the source and is missing on the target; take a new snapshot");
}

Cascades::Cascades(std::vector<ForeignKey> keys, bool folded, Selected selected, bool complete)
    : folded_(folded), selected_(std::move(selected))
{
  std::vector<bool> kept(keys.size(), false);
  for (bool changed = true; changed;)
  {
    changed = false;
    for (size_t i = 0; i < keys.size(); ++i)
    {
      if (kept[i] || (!Acts(keys[i].on_delete) && !Acts(keys[i].on_update))) continue;
      bool keep = selected_(keys[i].child);
      for (size_t j = 0; !keep && j < keys.size(); ++j) keep = kept[j] && Same(keys[i].child, keys[j].parent);
      if (keep) kept[i] = changed = true;
    }
  }
  for (size_t i = 0; i < keys.size(); ++i)
  {
    if (!kept[i]) continue;
    const auto &key = keys[i];
    if (key.columns.empty() || key.columns.size() != key.referenced.size() || (complete && !key.parent_columns))
      Fail(key, "the definition of " + Name(key.parent) + " is not readable; " + kGrant);
    for (const auto &column : key.referenced)
      if (key.parent_columns && (!column.ordinal || column.ordinal > key.parent_columns))
        Fail(key, "the definition of " + Name(key.parent) + " is not readable; " + kGrant);
    keys_.push_back(std::move(keys[i]));
  }
  Index();
}

Cascades Cascades::Load(const std::string &stored, bool folded, Selected selected)
{
  Cells cells(stored);
  std::vector<ForeignKey> keys;
  if (cells.Text() != "dt-foreign-keys-v1")
    throw std::runtime_error("DT foreign keys: unknown stored definition");
  while (!cells.Done())
  {
    ForeignKey key;
    for (auto *field : {&key.child.database, &key.child.table, &key.parent.database, &key.parent.table,
                        &key.name, &key.on_delete, &key.on_update})
      *field = cells.Text();
    key.parent_columns = cells.Number();
    for (uint64_t count = cells.Number(); count; --count)
    {
      key.columns.push_back(cells.Text());
      ReferencedColumn column;
      column.name = cells.Text();
      column.type = cells.Text();
      column.comparison = cells.Text();
      column.ordinal = cells.Number();
      key.referenced.push_back(std::move(column));
    }
    keys.push_back(std::move(key));
  }
  return Cascades(std::move(keys), folded, std::move(selected), false);
}

std::string Cascades::Store() const
{
  std::string out;
  Put(out, "dt-foreign-keys-v1");
  for (const auto &key : keys_)
  {
    for (const auto *field : {&key.child.database, &key.child.table, &key.parent.database, &key.parent.table,
                              &key.name, &key.on_delete, &key.on_update})
      Put(out, *field);
    Put(out, std::to_string(key.parent_columns));
    Put(out, std::to_string(key.columns.size()));
    for (size_t i = 0; i < key.columns.size(); ++i)
    {
      Put(out, key.columns[i]);
      Put(out, key.referenced[i].name);
      Put(out, key.referenced[i].type);
      Put(out, key.referenced[i].comparison);
      Put(out, std::to_string(key.referenced[i].ordinal));
    }
  }
  return out;
}

Cascades::Id Cascades::Key(const TableKey &table) const
{
  return folded_ ? Id(FoldName(table.database), FoldName(table.table)) : Id(table.database, table.table);
}

void Cascades::Index()
{
  watched_.clear();
  for (const auto &key : keys_)
  {
    auto &watched = watched_[Key(key.parent)];
    if (!key.parent_columns) continue;
    watched.count = key.parent_columns;
    for (const auto &column : key.referenced)
    {
      const size_t index = size_t(column.ordinal - 1);
      if (std::find(watched.columns.begin(), watched.columns.end(), index) == watched.columns.end())
        watched.columns.push_back(index);
    }
  }
}

std::vector<TableKey> Cascades::Children() const
{
  std::vector<TableKey> out;
  std::set<Id> seen;
  for (const auto &key : keys_)
    if (selected_(key.child) && seen.insert(Key(key.child)).second) out.push_back(key.child);
  return out;
}

std::vector<TableKey> Cascades::SelectedParents() const
{
  std::vector<TableKey> out;
  std::set<Id> seen;
  for (const auto &key : keys_)
    if (selected_(key.parent) && seen.insert(Key(key.parent)).second) out.push_back(key.parent);
  return out;
}

bool Cascades::Unsettled(const DdlPlan &plan) const
{
  const auto used = [&](const TableKey &table) {
    for (const auto &key : keys_)
      if (Same(key.child, table) || Same(key.parent, table)) return true;
    return false;
  };
  for (const auto &rename : plan.renames)
    if (used(rename.first) || used(rename.second)) return true;
  for (const auto &table : plan.dropped) if (used(table)) return true;
  if (plan.DropsDatabase())
    for (const auto &key : keys_) if (plan.Drops(key.child, folded_) || plan.Drops(key.parent, folded_)) return true;
  const TableKey table{plan.database, plan.table};
  if (plan.operation == "CREATE") return used(table);
  if (plan.operation != "ALTER") return false;
  if (!plan.drop_keys.empty()) return true;
  if (!plan.add_keys.empty()) return used(table);
  for (const auto &names : plan.changed)
    for (const auto &key : keys_)
      for (size_t i = 0; i < key.columns.size(); ++i)
        for (const auto &name : {names.first, names.second})
          if ((Same(key.child, table) && SameFolded(key.columns[i], name)) ||
              (Same(key.parent, table) && SameFolded(key.referenced[i].name, name))) return true;
  return false;
}

bool Cascades::Forget(const TableKey &child)
{
  const auto end = std::remove_if(keys_.begin(), keys_.end(), [&](const ForeignKey &key) { return Same(key.child, child); });
  if (end == keys_.end()) return false;
  keys_.erase(end, keys_.end());
  Index();
  return true;
}

bool Cascades::Named(const TableKey &child, const std::string &name) const
{
  return !name.empty() && std::any_of(keys_.begin(), keys_.end(), [&](const ForeignKey &key) {
    return Same(key.child, child) && SameConstraint(key.name, name);
  });
}

bool Cascades::IsParent(const TableKey &table) const { return watched_.count(Key(table)) != 0; }

const std::vector<size_t> *Cascades::Columns(const TableKey &table, uint64_t count, uint64_t hidden) const
{
  auto found = watched_.find(Key(table));
  if (found == watched_.end()) return nullptr;
  if (count < found->second.count || count - found->second.count > hidden)
    throw std::runtime_error("DT foreign keys: the columns of " + Name(table) +
                             " differ from the definition read from the source");
  return &found->second.columns;
}

bool Cascades::Relevant(const ParentChange &change) const
{
  for (const auto &key : keys_)
    if (Same(key.parent, change.table) && Acts(change.update ? key.on_update : key.on_delete)) return true;
  return false;
}

bool Cascades::KeepsReferenced(const TableKey &parent, const std::vector<ReferencedColumn> &columns)
{
  for (const auto &key : keys_)
    if (Same(key.parent, parent))
      for (const auto &column : key.referenced)
        if (!column.ordinal || column.ordinal > columns.size() || !SameFolded(columns[size_t(column.ordinal - 1)].name, column.name) ||
            FoldName(columns[size_t(column.ordinal - 1)].type) != FoldName(column.type)) return false;
  for (auto &key : keys_) if (Same(key.parent, parent)) key.parent_columns = columns.size();
  Index();
  return true;
}

bool Cascades::OnlyDeletes(const TableKey &parent) const
{
  return std::none_of(keys_.begin(), keys_.end(), [&](const ForeignKey &key) { return Same(key.parent, parent) && key.on_delete == "SET NULL"; });
}

bool Cascades::Reaches(const TableKey &parent, const std::vector<TableKey> &tables) const
{
  std::vector<TableKey> reached{parent};
  for (size_t i = 0; i < reached.size(); ++i)
    for (const auto &key : keys_)
    {
      if (!Acts(key.on_delete) || !Same(key.parent, reached[i])) continue;
      if (std::any_of(tables.begin(), tables.end(), [&](const TableKey &table) { return Same(table, key.child); })) return true;
      if (std::none_of(reached.begin(), reached.end(), [&](const TableKey &table) { return Same(table, key.child); })) reached.push_back(key.child);
    }
  return false;
}

bool Cascades::Literals(const ForeignKey &key, const ParentChange &change, const std::vector<ParentValue> &values,
                        Row &row) const
{
  row.clear();
  for (const auto &column : key.referenced)
  {
    const auto position = std::find(change.columns.begin(), change.columns.end(), size_t(column.ordinal - 1));
    if (position == change.columns.end()) Fail(key, "a key column is absent from the row");
    const auto &value = values[size_t(position - change.columns.begin())];
    if (value.kind == ParentValue::Null) return false;
    if (value.kind == ParentValue::Integer && IsInteger(column))
      row.push_back(IntegerLiteral(key, column, value.bytes));
    else if (value.kind == ParentValue::Text && IsText(column))
      row.push_back(TextLiteral(key, value.bytes));
    else if (value.kind == ParentValue::Text && IsBytes(column))
      row.push_back(BytesLiteral(column, value.bytes));
    else
      Fail(key, "column type or collation of " + column.name + " (" + column.type + ") is not supported");
  }
  return true;
}

bool Cascades::Spreads(const ForeignKey &key, bool erase) const
{
  for (const auto &next : keys_)
  {
    if (!Same(next.parent, key.child)) continue;
    if (erase && Acts(next.on_delete)) return true;
    if (erase || !Acts(next.on_update)) continue;
    for (const auto &column : next.referenced)
      for (const auto &changed : key.columns)
        if (FoldName(column.name) == FoldName(changed)) return true;
  }
  return false;
}

void Cascades::CheckReferences(const ForeignKey &key) const
{
  for (const auto &next : keys_)
  {
    if (!Same(next.parent, key.child) || !Acts(next.on_update)) continue;
    for (const auto &column : next.referenced)
      for (const auto &changed : key.columns)
        if (FoldName(column.name) == FoldName(changed))
          Fail(key, "the changed column is itself referenced by " + next.name + " with ON UPDATE " + next.on_update);
  }
}

void Cascades::CheckWritten(const ForeignKey &key, const std::vector<TableKey> &written) const
{
  for (const auto &table : written)
    if (Same(table, key.child)) Fail(key, "the same statement also writes rows into this table");
}

std::string Cascades::KeepTimes(const TableKey &table, Target &target) const
{
  const auto name = [&](const char *column, const std::string &value) {
    std::string literal = "'";
    for (char c : value) { literal += c; if (c == '\'') literal += c; }
    literal += "'";
    return folded_ ? std::string("LOWER(") + column + ")=LOWER(" + literal + ")" : column + ("=" + literal);
  };
  const auto known = times_.find(Key(table));
  if (known != times_.end()) return known->second;
  std::string out;
  for (const auto &row : target.Read("SELECT COLUMN_NAME FROM information_schema.COLUMNS WHERE " +
                                     name("TABLE_SCHEMA", table.database) + " AND " +
                                     name("TABLE_NAME", table.table) + " AND EXTRA LIKE '%on update%'", 1))
    out += ", " + Quote(row[0]) + "=" + Quote(row[0]);
  times_.emplace(Key(table), out);
  return out;
}

void Cascades::Delete(const ForeignKey &key, const std::vector<Row> &rows, const std::vector<TableKey> &written,
                      unsigned depth, Visited &visited, Target &target) const
{
  if (rows.empty()) return;
  if (!selected_(key.child))
  {
    if (!Spreads(key, key.on_delete == "CASCADE")) return;
    Fail(key, "the table is not transferred, but its rows cascade further into transferred tables");
  }
  CheckText(key, target);
  const size_t keys = key.columns.size() == 1 ? kSingleKeysPerStatement : kKeysPerStatement;
  for (size_t first = 0; first < rows.size(); first += keys)
  {
    const size_t end = std::min(rows.size(), first + keys);
    std::string where = "(" + Match(key, rows[first]) + ")";
    if (key.columns.size() == 1 && end - first > 1)
    {
      const auto column = Quote(key.columns[0]);
      where = (IsText(key.referenced[0]) ? "RTRIM(" + column + ")" : column) + " IN (";
      for (size_t i = first; i < end; ++i) where += (i == first ? "" : ",") + rows[i][0];
      where += ")";
    }
    else for (size_t i = first + 1; i < end; ++i) where += " OR (" + Match(key, rows[i]) + ")";
    const bool last = key.on_delete == "CASCADE" && !Spreads(key, true) &&
        std::none_of(written.begin(), written.end(), [&](const TableKey &table) { return Same(table, key.child); });
    if (!last && !Any(target, key, where)) continue;
    if (depth > kMaxDepth) Fail(key, "the cascade is deeper than 15 levels");
    CheckWritten(key, written);
    if (key.on_delete == "SET NULL")
    {
      CheckReferences(key);
      target.Run("UPDATE " + Quote(key.child) + " SET " + Assign(key, nullptr) + KeepTimes(key.child, target) + " WHERE " + where);
      continue;
    }
    for (const auto &next : keys_)
    {
      if (!Same(next.parent, key.child) || !Acts(next.on_delete)) continue;
      std::string columns, present;
      for (const auto &column : next.referenced)
      {
        if (!IsInteger(column) && !IsText(column) && !IsBytes(column)) Fail(next, "column type or collation of " + column.name + " (" + column.type + ") is not supported");
        columns += (columns.empty() ? "" : ",") + Quote(column.name);
        present += " AND " + Quote(column.name) + " IS NOT NULL";
      }
      auto found = target.Read("SELECT DISTINCT " + columns + " FROM " + Quote(key.child) + " WHERE (" + where + ")" +
                               present, unsigned(next.referenced.size()));
      for (auto &row : found)
        for (size_t i = 0; i < row.size(); ++i)
          if (IsText(next.referenced[i])) row[i] = TextLiteral(next, row[i]);
          else if (IsBytes(next.referenced[i])) row[i] = BytesLiteral(next.referenced[i], row[i]);
      found.erase(std::remove_if(found.begin(), found.end(), [&](const Row &row) {
                    return !visited.emplace(&next, row).second;
                  }), found.end());
      Delete(next, found, written, depth + 1, visited, target);
    }
    target.Run("DELETE FROM " + Quote(key.child) + " WHERE " + where);
  }
}

void Cascades::Replay(const ParentChange &change, Target &target) const
{
  static const std::vector<TableKey> none;
  const auto &written = change.written ? *change.written : none;
  Row before, after;
  for (const auto &key : keys_)
  {
    if (change.update || !Same(key.parent, change.table) || !Acts(key.on_delete)) continue;
    std::vector<Row> rows;
    for (const auto &values : change.before)
      if (Literals(key, change, values, before)) rows.push_back(before);
    Visited visited;
    for (const auto &row : rows) visited.emplace(&key, row);
    Delete(key, rows, written, 1, visited, target);
  }
  if (!change.update) return;
  for (size_t i = 0; i < change.before.size(); ++i)
    for (const auto &key : keys_)
    {
      if (!Same(key.parent, change.table) || !Acts(key.on_update)) continue;
      if (!Literals(key, change, change.before[i], before)) continue;
      const bool assigned = Literals(key, change, change.after[i], after);
      if (assigned && before == after) continue;
      if (!selected_(key.child))
      {
        if (!Spreads(key, false)) continue;
        Fail(key, "the table is not transferred, but its rows cascade further into transferred tables");
      }
      CheckText(key, target);
      const auto where = Match(key, before);
      if (!Any(target, key, where)) continue;
      CheckWritten(key, written);
      CheckReferences(key);
      for (const auto &column : key.referenced)
        if (IsText(column)) Fail(key, "ON UPDATE of a text key is not supported");
      if (!assigned && key.on_update == "CASCADE") Fail(key, "the new key is NULL");
      target.Run("UPDATE " + Quote(key.child) + " SET " +
                 Assign(key, key.on_update == "CASCADE" ? &after : nullptr) +
                 KeepTimes(key.child, target) + " WHERE " + where);
    }
}

bool Cascades::Follow(const DdlPlan &plan)
{
  const TableKey table{plan.database, plan.table};
  bool changed = false;
  times_.clear();
  const auto forget = [&](const TableKey &child) {
    const auto end = std::remove_if(keys_.begin(), keys_.end(), [&](const ForeignKey &key) { return Same(key.child, child); });
    changed |= end != keys_.end();
    keys_.erase(end, keys_.end());
  };
  for (const auto &child : plan.dropped) forget(child);
  if (plan.DropsDatabase())
  {
    const auto end = std::remove_if(keys_.begin(), keys_.end(), [&](const ForeignKey &key) { return plan.Drops(key.child, folded_); });
    changed |= end != keys_.end();
    keys_.erase(end, keys_.end());
  }
  if ((plan.operation == "CREATE" && (plan.replace || !plan.if_exists)) || (plan.operation == "ALTER" && plan.engine_without_keys)) forget(table);
  if (!plan.changed.empty())
  {
    const auto rename = [&](std::string &column) {
      for (const auto &names : plan.changed)
        if (FoldName(names.first) == FoldName(column))
        {
          changed |= names.second != column;
          column = names.second;
          return;
        }
    };
    for (auto &key : keys_)
    {
      if (Same(key.child, table)) for (auto &column : key.columns) rename(column);
      if (Same(key.parent, table)) for (auto &column : key.referenced) rename(column.name);
    }
  }
  for (const auto &name : plan.drop_keys)
  {
    const auto own = [&](const ForeignKey &key) { return Same(key.child, table) && SameConstraint(key.name, name); };
    const auto end = std::remove_if(keys_.begin(), keys_.end(), own);
    changed |= end != keys_.end();
    if (end != keys_.end() || !GeneratedName(name))
    {
      keys_.erase(end, keys_.end());
      continue;
    }
    const auto unnamed = [&](const ForeignKey &key) { return Same(key.child, table) && key.name.empty(); };
    if (std::any_of(keys_.begin(), keys_.end(), unnamed))
      throw std::runtime_error("DT foreign keys: the source dropped the constraint " + name + " of " + Name(table) +
                               ", and it is not known if this is its cascading foreign key that was created without a name; "
                               "take a new snapshot");
  }
  if (!plan.renames.empty())
  {
    for (const auto &rename : plan.renames)
    {
      if (IsParent(rename.second) && !selected_(rename.second))
        throw std::runtime_error("DT foreign keys: " + Name(rename.second) + " is not transferred, but transferred "
                                 "tables cascade from it, and another table took its name; take a new snapshot");
      for (auto &key : keys_)
        if (Same(key.child, rename.first)) AddRenamed(key.name, rename.first.table, rename.second.table);
      for (auto &key : keys_)
        for (auto *side : {&key.child, &key.parent})
          if (Same(*side, rename.first))
          {
            *side = rename.second;
            changed = true;
          }
      Index();
    }
  }
  if ((plan.operation == "ALTER" || plan.operation == "CREATE") && !plan.selected && !plan.keeps_parent && IsParent(table))
    throw std::runtime_error("DT foreign keys: " + Name(table) + " is not transferred, but transferred tables "
                             "cascade from it, and its columns changed; take a new snapshot");
  if (changed) Index();
  return changed;
}

void Cascades::Add(std::vector<ForeignKey> keys)
{
  for (auto &key : keys) keys_.push_back(std::move(key));
  *this = Cascades(std::move(keys_), folded_, std::move(selected_), false);
}

void Cascades::NameKeys(const TableKey &child, const std::function<std::string(const ForeignKey &)> &find)
{
  for (auto &key : keys_)
    if (key.name.empty() && Same(key.child, child)) key.name = find(key);
}

void Cascades::CheckCollations(const TableKey &child, const std::vector<ReferencedColumn> &columns)
{
  for (auto &key : keys_)
  {
    if (!Same(key.child, child)) continue;
    for (size_t i = 0; i < key.columns.size(); ++i)
      for (const auto &column : columns)
        if (FoldName(column.name) == FoldName(key.columns[i]) && column.comparison != key.referenced[i].comparison)
          key.referenced[i].comparison.clear();
  }
}

std::vector<TableKey> Cascades::Describe(const TableKey &parent, const std::vector<ReferencedColumn> &columns)
{
  std::vector<TableKey> waiting;
  for (auto &key : keys_)
  {
    if (!Same(key.parent, parent)) continue;
    key.parent_columns = columns.size();
    for (auto &referenced : key.referenced)
    {
      auto found = std::find_if(columns.begin(), columns.end(), [&](const ReferencedColumn &column) {
        return FoldName(column.name) == FoldName(referenced.name);
      });
      if (found == columns.end()) Fail(key, "a referenced column is missing from " + Name(parent));
      const auto comparison = referenced.ordinal ? referenced.comparison : found->comparison;
      if (!referenced.ordinal) waiting.push_back(key.child);
      referenced = *found;
      referenced.comparison = comparison;
    }
  }
  Index();
  return waiting;
}

}
