#include "cascade.h"
#include "ddl.h"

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
  throw std::runtime_error("DT foreign keys: cannot repeat the cascade of " + key.name + " on " +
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

std::string Lower(std::string text)
{
  for (char &c : text) if (c >= 'A' && c <= 'Z') c += 'a' - 'A';
  return text;
}

bool Acts(const std::string &rule) { return rule == "CASCADE" || rule == "SET NULL"; }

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

bool IsText(const ReferencedColumn &column)
{
  const auto type = Lower(column.type);
  return (type.rfind("varchar", 0) == 0 || type.rfind("char", 0) == 0) && !column.comparison.empty();
}

bool IsInteger(const ReferencedColumn &column)
{
  const auto type = Lower(column.type);
  for (const char *name : {"tinyint", "smallint", "mediumint", "int", "bigint"})
    if (type.rfind(name, 0) == 0) return true;
  return false;
}

const std::string kPrintable = "text keys are supported only with printable ASCII characters";

bool IsDate(const ReferencedColumn &column) { return Lower(column.type) == "date"; }

bool IsDecimal(const ReferencedColumn &column) { return Lower(column.type).rfind("decimal(", 0) == 0; }

std::string Unsupported(const ReferencedColumn &column)
{
  return "column type or collation of " + column.name + " (" + column.type + ") is not supported";
}

std::string TextLiteral(const std::string &value)
{
  std::string out = "'";
  for (unsigned char c : value)
  {
    if (c < 32 || c > 126) return {};
    out += char(c);
    if (c == '\'') out += '\'';
  }
  while (out.size() > 1 && out.back() == ' ') out.pop_back();
  return out + "'";
}

bool IsBytes(const ReferencedColumn &column)
{
  const auto type = Lower(column.type);
  return type.rfind("binary(", 0) == 0 || type.rfind("varbinary(", 0) == 0;
}

std::string BytesLiteral(const ReferencedColumn &column, std::string value)
{
  static const char digits[] = "0123456789ABCDEF";
  const auto type = Lower(column.type);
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
  if (Lower(column.type).find("unsigned") != std::string::npos) return std::to_string(number);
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

bool Known(const ReferencedColumn &column)
{
  return IsInteger(column) || IsText(column) || IsBytes(column) || IsDate(column) || IsDecimal(column);
}

std::string Where(const ForeignKey &key, const std::vector<std::vector<std::string>> &rows, size_t first, size_t end)
{
  std::string where = "(" + Match(key, rows[first]) + ")";
  if (key.columns.size() == 1 && end - first > 1)
  {
    const auto column = Quote(key.columns[0]);
    where = (IsText(key.referenced[0]) ? "RTRIM(" + column + ")" : column) + " IN (";
    for (size_t i = first; i < end; ++i) where += (i == first ? "" : ",") + rows[i][0];
    where += ")";
  }
  else for (size_t i = first + 1; i < end; ++i) where += " OR (" + Match(key, rows[i]) + ")";
  return where;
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
      Fail(key, kPrintable);
}
}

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
  return out;
}

SourceTables::Id SourceTables::Key(const TableKey &table) const
{
  return folded_ ? Id(Lower(table.database), Lower(table.table)) : Id(table.database, table.table);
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

static std::vector<TableKey> Dropped(const DdlPlan &plan)
{
  auto tables = plan.dropped;
  tables.insert(tables.end(), plan.excluded_dropped.begin(), plan.excluded_dropped.end());
  return tables;
}

static std::vector<std::pair<TableKey, TableKey>> Renames(const DdlPlan &plan)
{
  auto renames = plan.renames;
  renames.insert(renames.end(), plan.excluded_renames.begin(), plan.excluded_renames.end());
  return renames;
}

bool SourceTables::Follow(const DdlPlan &plan)
{
  if (waiting_.empty()) return false;
  const auto before = Store();
  if (plan.operation == "CREATE" && plan.selected)
  {
    missing_.erase(Key({plan.database, plan.table}));
    created_.insert(Key({plan.database, plan.table}));
  }
  for (const auto &table : Dropped(plan)) created_.erase(Key(table));
  for (const auto &rename : Renames(plan))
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

Cascades::Cascades(std::vector<ForeignKey> keys, bool folded, Selected selected)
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
    if (key.absent)
    {
      keys_.push_back(std::move(keys[i]));
      continue;
    }
    if (key.columns.empty() || key.columns.size() != key.referenced.size() || !key.parent_columns)
      Fail(key, "the definition of " + Name(key.parent) + " is not readable; " + kGrant);
    for (const auto &column : key.referenced)
      if (!column.ordinal || column.ordinal > key.parent_columns)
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
    key.absent = !key.parent_columns;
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
  return Cascades(std::move(keys), folded, std::move(selected));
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
  return folded_ ? Id(Lower(table.database), Lower(table.table)) : Id(table.database, table.table);
}

void Cascades::Index()
{
  watched_.clear();
  for (const auto &key : keys_)
  {
    if (key.absent) continue;
    auto &watched = watched_[Key(key.parent)];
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
    if (!key.absent && selected_(key.parent) && seen.insert(Key(key.parent)).second) out.push_back(key.parent);
  return out;
}

bool Cascades::Unsettled(const DdlPlan &plan) const
{
  const auto used = [&](const TableKey &table) {
    for (const auto &key : keys_)
      if (Same(key.child, table) || Same(key.parent, table)) return true;
    return false;
  };
  for (const auto &rename : Renames(plan))
    if (used(rename.first) || used(rename.second)) return true;
  const auto dropped = Dropped(plan);
  if (std::any_of(dropped.begin(), dropped.end(), used)) return true;
  return plan.operation == "CREATE" && used({plan.database, plan.table});
}

bool Cascades::ActsOn(const TableKey &child) const
{
  return std::any_of(keys_.begin(), keys_.end(), [&](const ForeignKey &key) { return Same(key.child, child); });
}

bool Cascades::Involves(const TableKey &table) const
{
  return std::any_of(keys_.begin(), keys_.end(),
                     [&](const ForeignKey &key) { return Same(key.child, table) || Same(key.parent, table); });
}

bool Cascades::IsParent(const TableKey &table) const { return watched_.count(Key(table)) != 0; }

const std::vector<size_t> *Cascades::Columns(const TableKey &table, uint64_t count) const
{
  auto found = watched_.find(Key(table));
  if (found == watched_.end()) return nullptr;
  if (found->second.count != count)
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

Cascades::Found Cascades::Literals(const ForeignKey &key, const ParentChange &change,
                                   const std::vector<ParentValue> &values, Row &row, std::string &reason) const
{
  row.clear();
  Found found = Found::Value;
  for (const auto &column : key.referenced)
  {
    const auto position = std::find(change.columns.begin(), change.columns.end(), size_t(column.ordinal - 1));
    if (position == change.columns.end()) Fail(key, "a key column is absent from the row");
    const auto &value = values[size_t(position - change.columns.begin())];
    if (value.kind == ParentValue::Null) return Found::Null;
    if (value.kind == ParentValue::Integer && IsInteger(column))
      row.push_back(IntegerLiteral(key, column, value.bytes));
    else if (value.kind == ParentValue::Text && IsText(column))
    {
      row.push_back(TextLiteral(value.bytes));
      if (row.back().empty()) { reason = kPrintable; found = Found::Unknown; }
    }
    else if (value.kind == ParentValue::Text && IsBytes(column))
      row.push_back(BytesLiteral(column, value.bytes));
    else if (value.kind == ParentValue::Date && IsDate(column))
      row.push_back("DATE'" + value.bytes + "'");
    else if (value.kind == ParentValue::Decimal && IsDecimal(column) && !value.bytes.empty())
      row.push_back(value.bytes);
    else
    {
      reason = Unsupported(column);
      found = Found::Unknown;
      row.emplace_back();
    }
  }
  return found;
}

void Cascades::Refuse(const ForeignKey &key, const std::string &reason, Target &target) const
{
  if (selected_(key.child))
  {
    std::string where;
    for (const auto &column : key.columns) where += (where.empty() ? "" : " AND ") + Quote(column) + " IS NOT NULL";
    if (!Any(target, key, where)) return;
  }
  else if (!Spreads(key, true))
    return;
  Fail(key, reason);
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
        if (Lower(column.name) == Lower(changed)) return true;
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
        if (Lower(column.name) == Lower(changed))
          Fail(key, "the changed column is itself referenced by " + next.name + " with ON UPDATE " + next.on_update);
  }
}

void Cascades::CheckWritten(const ForeignKey &key, const std::vector<TableKey> &written) const
{
  for (const auto &table : written)
    if (Same(table, key.child)) Fail(key, "the same statement also writes rows into this table");
}

std::string Cascades::Named(const char *column, const std::string &value) const
{
  std::string literal = "'";
  for (char c : value) { literal += c; if (c == '\'') literal += c; }
  literal += "'";
  return folded_ ? std::string("LOWER(") + column + ")=LOWER(" + literal + ")" : column + ("=" + literal);
}

std::string Cascades::KeepTimes(const TableKey &table, Target &target) const
{
  const auto known = times_.find(Key(table));
  if (known != times_.end()) return known->second;
  std::string out;
  for (const auto &row : target.Read("SELECT COLUMN_NAME FROM information_schema.COLUMNS WHERE " +
                                     Named("TABLE_SCHEMA", table.database) + " AND " +
                                     Named("TABLE_NAME", table.table) + " AND EXTRA LIKE '%on update%'", 1))
    out += ", " + Quote(row[0]) + "=" + Quote(row[0]);
  times_.emplace(Key(table), out);
  return out;
}

bool Cascades::InPrimaryKey(const ForeignKey &key, Target &target) const
{
  auto known = primary_.find(Key(key.child));
  if (known == primary_.end())
  {
    std::vector<std::string> columns;
    for (const auto &row : target.Read("SELECT COLUMN_NAME FROM information_schema.STATISTICS WHERE " +
                                       Named("TABLE_SCHEMA", key.child.database) + " AND " +
                                       Named("TABLE_NAME", key.child.table) + " AND INDEX_NAME='PRIMARY'", 1))
      columns.push_back(Lower(row[0]));
    known = primary_.emplace(Key(key.child), std::move(columns)).first;
  }
  return std::any_of(key.columns.begin(), key.columns.end(), [&](const std::string &column) {
    return std::find(known->second.begin(), known->second.end(), Lower(column)) != known->second.end();
  });
}

void Cascades::Update(const ForeignKey &key, const std::vector<Move> &moves, const std::vector<TableKey> &written,
                      Target &target) const
{
  if (moves.empty()) return;
  if (!selected_(key.child))
  {
    if (!Spreads(key, false)) return;
    Fail(key, "the table is not transferred, but its rows cascade further into transferred tables");
  }
  CheckText(key, target);
  const bool cascade = key.on_update == "CASCADE";
  const bool apart = cascade && moves.size() > 1 && InPrimaryKey(key, target);
  const bool timed = cascade && moves.size() > 1 && !KeepTimes(key.child, target).empty();
  const size_t keys = key.columns.size() == 1 ? kSingleKeysPerStatement : timed ? 1 : kKeysPerStatement;
  std::vector<Row> before;
  std::set<Row> moved_from, moved_to;
  size_t first = 0;
  const auto flush = [&](size_t end) {
    if (before.empty()) return;
    const auto where = Where(key, before, 0, before.size());
    if (Any(target, key, where))
    {
      CheckWritten(key, written);
      CheckReferences(key);
      for (const auto &column : key.referenced)
        if (IsText(column)) Fail(key, "ON UPDATE of a text key is not supported");
      if (cascade)
        for (size_t i = first; i < end; ++i)
          if (!moves[i].assigned) Fail(key, "the new key is NULL");
      if (!cascade || before.size() == 1)
        target.Run("UPDATE " + Quote(key.child) + " SET " + Assign(key, cascade ? &moves[first].after : nullptr) +
                   KeepTimes(key.child, target) + " WHERE " + (before.size() == 1 ? Match(key, before[0]) : where));
      else if (timed)
      {
        const auto column = Quote(key.columns[0]);
        std::string cases;
        for (size_t i = first; i < end; ++i) cases += " WHEN " + moves[i].before[0] + " THEN " + moves[i].after[0];
        target.Run("UPDATE " + Quote(key.child) + " SET " + column + "=CASE " + column + cases + " END" +
                   KeepTimes(key.child, target) + " WHERE " + where);
      }
      else
      {
        std::string values, names, on, set;
        for (size_t i = first; i < end; ++i)
        {
          std::string row;
          for (const auto &value : moves[i].before) row += (row.empty() ? "" : ",") + value;
          for (const auto &value : moves[i].after) row += "," + value;
          values += (values.empty() ? "(" : ",(") + row + ")";
        }
        for (const char *side : {"dt_old", "dt_new"})
          for (size_t c = 0; c < key.columns.size(); ++c)
            names += (names.empty() ? "" : ",") + (side + std::to_string(c));
        for (size_t c = 0; c < key.columns.size(); ++c)
        {
          const auto column = Quote(key.child) + "." + Quote(key.columns[c]);
          on += (c ? " AND " : "") + column + "=dt_keys.dt_old" + std::to_string(c);
          set += (c ? ", " : "") + column + "=dt_keys.dt_new" + std::to_string(c);
        }
        target.Run("UPDATE " + Quote(key.child) + " JOIN (VALUES " + values + ") dt_keys(" + names + ") ON " + on +
                   " SET " + set + KeepTimes(key.child, target));
      }
    }
    before.clear();
    moved_from.clear();
    moved_to.clear();
    first = end;
  };
  for (size_t i = 0; i < moves.size(); ++i)
  {
    const auto &move = moves[i];
    if (before.size() == keys || moved_from.count(move.before) || moved_to.count(move.before) ||
        (apart && moved_from.count(move.after)))
      flush(i);
    before.push_back(move.before);
    moved_from.insert(move.before);
    if (move.assigned) moved_to.insert(move.after);
  }
  flush(moves.size());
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
    const auto where = Where(key, rows, first, end);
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
      std::string columns, present, unknown;
      for (const auto &column : next.referenced)
      {
        if (!Known(column)) unknown = Unsupported(column);
        columns += (columns.empty() ? "" : ",") + Quote(column.name);
        present += " AND " + Quote(column.name) + " IS NOT NULL";
      }
      if (!unknown.empty())
      {
        Refuse(next, unknown, target);
        continue;
      }
      auto found = target.Read("SELECT DISTINCT " + columns + " FROM " + Quote(key.child) + " WHERE (" + where + ")" +
                               present, unsigned(next.referenced.size()));
      bool unprintable = false;
      for (auto &row : found)
        for (size_t i = 0; i < row.size(); ++i)
          if (IsText(next.referenced[i]))
          {
            row[i] = TextLiteral(row[i]);
            unprintable = unprintable || row[i].empty();
          }
          else if (IsBytes(next.referenced[i])) row[i] = BytesLiteral(next.referenced[i], row[i]);
          else if (IsDate(next.referenced[i])) row[i] = "DATE'" + row[i] + "'";
      if (unprintable)
      {
        Refuse(next, kPrintable, target);
        found.erase(std::remove_if(found.begin(), found.end(), [](const Row &row) {
                      return std::any_of(row.begin(), row.end(), [](const std::string &value) { return value.empty(); });
                    }), found.end());
      }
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
  Row row;
  std::string reason;
  for (const auto &key : keys_)
  {
    if (!Same(key.parent, change.table) || !Acts(change.update ? key.on_update : key.on_delete)) continue;
    std::vector<Row> rows;
    std::vector<Move> moves;
    std::string refused;
    for (size_t i = 0; i < change.before.size(); ++i)
    {
      const auto found = Literals(key, change, change.before[i], row, reason);
      if (found == Found::Null) continue;
      if (found == Found::Unknown) { refused = reason; continue; }
      if (!change.update) { rows.push_back(row); continue; }
      Move move{row, {}, false};
      const auto next = Literals(key, change, change.after[i], move.after, reason);
      if (next == Found::Unknown) { refused = reason; continue; }
      move.assigned = next == Found::Value;
      if (!move.assigned || move.before != move.after) moves.push_back(std::move(move));
    }
    if (!refused.empty()) Refuse(key, refused, target);
    if (change.update)
      Update(key, moves, written, target);
    else
    {
      Visited visited;
      for (const auto &deleted : rows) visited.emplace(&key, deleted);
      Delete(key, rows, written, 1, visited, target);
    }
  }
}

bool Cascades::Follow(const DdlPlan &plan)
{
  const TableKey table{plan.database, plan.table};
  bool changed = false;
  times_.clear();
  primary_.clear();
  const auto renames = Renames(plan);
  for (const auto &key : keys_)
  {
    if (!key.absent) continue;
    const bool made = plan.operation == "CREATE" && Same(key.parent, table);
    if (made || std::any_of(renames.begin(), renames.end(),
                            [&](const std::pair<TableKey, TableKey> &rename) { return Same(key.parent, rename.second); }))
      throw std::runtime_error("DT foreign keys: " + Name(key.parent) + " was created on the source and " + Name(key.child) +
                               " has a cascading foreign key to it; take a new snapshot");
  }
  if (plan.operation == "ALTER" && !plan.selected && IsParent(table))
    throw std::runtime_error("DT foreign keys: " + Name(table) + " is not transferred, but transferred tables "
                             "cascade from it, and its columns changed; take a new snapshot");
  if (plan.operation == "DROP")
  {
    const auto tables = Dropped(plan);
    const auto end = std::remove_if(keys_.begin(), keys_.end(), [&](const ForeignKey &key) {
      return std::any_of(tables.begin(), tables.end(), [&](const TableKey &dropped) { return Same(key.child, dropped); });
    });
    changed = end != keys_.end();
    keys_.erase(end, keys_.end());
  }
  else if (!renames.empty())
  {
    for (const auto &rename : renames)
    {
      if (IsParent(rename.second) && !selected_(rename.second))
        throw std::runtime_error("DT foreign keys: " + Name(rename.second) + " is not transferred, but transferred "
                                 "tables cascade from it, and another table took its name; take a new snapshot");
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
  else if (plan.operation == "CREATE" && !plan.selected && IsParent(table))
    throw std::runtime_error("DT foreign keys: " + Name(table) + " is not transferred, but transferred tables "
                             "cascade from it, and its columns changed; take a new snapshot");
  if (changed) Index();
  return changed;
}

void Cascades::CheckCollations(const TableKey &child, const std::vector<ReferencedColumn> &columns)
{
  for (auto &key : keys_)
  {
    if (!Same(key.child, child)) continue;
    for (size_t i = 0; i < key.columns.size(); ++i)
      for (const auto &column : columns)
        if (Lower(column.name) == Lower(key.columns[i]) && column.comparison != key.referenced[i].comparison)
          key.referenced[i].comparison.clear();
  }
}

void Cascades::Describe(const TableKey &parent, const std::vector<ReferencedColumn> &columns)
{
  for (auto &key : keys_)
  {
    if (!Same(key.parent, parent)) continue;
    key.parent_columns = columns.size();
    for (auto &referenced : key.referenced)
    {
      auto found = std::find_if(columns.begin(), columns.end(), [&](const ReferencedColumn &column) {
        return Lower(column.name) == Lower(referenced.name);
      });
      if (found == columns.end()) Fail(key, "a referenced column is missing from " + Name(parent));
      const auto comparison = referenced.comparison;
      referenced = *found;
      referenced.comparison = comparison;
    }
  }
  Index();
}

}
