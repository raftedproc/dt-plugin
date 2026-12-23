#include "layout.h"
#include "ddl.h"
#include "names.h"

#include <stdexcept>

namespace myduck::cdc
{
namespace
{
void Put(std::string &out, const std::string &value) { out += std::to_string(value.size()) + ":" + value; }

std::string Take(const std::string &text, size_t &offset)
{
  const size_t colon = text.find(':', offset);
  const auto digits = text.substr(offset, colon == std::string::npos ? 0 : colon - offset);
  if (digits.empty() || digits.size() > 9 || digits.find_first_not_of("0123456789") != std::string::npos ||
      std::stoul(digits) > text.size() - colon - 1)
    throw std::runtime_error("DT: damaged list of source columns");
  offset = colon + 1 + std::stoul(digits);
  return text.substr(colon + 1, std::stoul(digits));
}
}

bool Utf8Charset(const std::string &charset)
{
  return charset.empty() || charset == "utf8mb4" || charset == "utf8mb3" || charset == "utf8" || charset == "ascii" ||
         charset == "binary";
}

std::string CollationCharset(const std::string &collation) { return FoldName(collation.substr(0, collation.find('_'))); }

Layouts Layouts::Load(const std::string &stored, bool folded)
{
  Layouts out(folded);
  size_t offset = 0;
  if (stored.empty()) return out;
  for (auto count = std::stoul("0" + Take(stored, offset)); count; --count)
  {
    const auto name = Take(stored, offset);
    out.databases_[name] = Take(stored, offset);
  }
  while (offset < stored.size())
  {
    Id id;
    id.first = Take(stored, offset);
    id.second = Take(stored, offset);
    auto &table = out.tables_[id];
    table.collation = Take(stored, offset);
    for (auto count = std::stoul("0" + Take(stored, offset)); count; --count)
    {
      const auto name = Take(stored, offset);
      table.charsets[name] = Take(stored, offset);
    }
  }
  return out;
}

std::string Layouts::Store() const
{
  std::string out;
  Put(out, std::to_string(databases_.size()));
  for (const auto &database : databases_)
  {
    Put(out, database.first);
    Put(out, database.second);
  }
  for (const auto &table : tables_)
  {
    Put(out, table.first.first);
    Put(out, table.first.second);
    Put(out, table.second.collation);
    Put(out, std::to_string(table.second.charsets.size()));
    for (const auto &column : table.second.charsets)
    {
      Put(out, column.first);
      Put(out, column.second);
    }
  }
  return out;
}

Layouts::Id Layouts::Key(const TableKey &table) const
{
  return folded_ ? Id(FoldName(table.database), FoldName(table.table)) : Id(table.database, table.table);
}

const std::string *Layouts::Database(const std::string &name) const
{
  const auto found = databases_.find(folded_ ? FoldName(name) : name);
  return found == databases_.end() ? nullptr : &found->second;
}

void Layouts::SetDatabase(const std::string &name, const std::string &collation)
{
  databases_[folded_ ? FoldName(name) : name] = collation;
}

void Layouts::ForgetDatabase(const std::string &name) { databases_.erase(folded_ ? FoldName(name) : name); }

const TableLayout *Layouts::Find(const TableKey &table) const
{
  const auto found = tables_.find(Key(table));
  return found == tables_.end() ? nullptr : &found->second;
}

void Layouts::Set(const TableKey &table, TableLayout layout)
{
  if (Utf8Charset(CollationCharset(layout.collation))) layout.collation.clear();
  for (auto column = layout.charsets.begin(); column != layout.charsets.end();)
    column = Utf8Charset(column->second) ? layout.charsets.erase(column) : std::next(column);
  if (layout.Ordinary()) tables_.erase(Key(table));
  else tables_[Key(table)] = std::move(layout);
}

bool Layouts::Follow(const DdlPlan &plan, bool exists, const TextColumns &text_columns)
{
  const auto before = Store();
  const TableKey table{plan.database, plan.table};
  for (const auto &dropped : plan.dropped) tables_.erase(Key(dropped));
  if (plan.DropsDatabase()) ForgetDatabase(plan.database);
  for (auto table_layout = tables_.begin(); table_layout != tables_.end();)
    table_layout = plan.Drops({table_layout->first.first, table_layout->first.second}, folded_) ? tables_.erase(table_layout) :
                                                                                                  std::next(table_layout);
  if ((plan.operation == "CREATE DATABASE" || plan.operation == "ALTER DATABASE") && !plan.collation.empty())
    SetDatabase(plan.database, plan.collation);
  if (plan.operation == "CREATE" && plan.selected && !exists)
  {
    TableLayout layout;
    const auto *like = plan.like.table.empty() ? nullptr : Find(plan.like);
    if (like) layout = *like;
    layout.collation = like ? layout.collation : plan.collation;
    for (const auto &column : plan.texts) layout.charsets[FoldName(column.first)] = column.second;
    Set(table, std::move(layout));
  }
  if (plan.operation == "ALTER" && plan.selected)
  {
    const auto *known = Find(table);
    TableLayout layout = known ? *known : TableLayout();
    std::map<std::string, std::string> renamed;
    for (const auto &names : plan.changed)
    {
      const auto found = layout.charsets.find(FoldName(names.first));
      if (found == layout.charsets.end()) continue;
      renamed[FoldName(names.second)] = found->second;
      layout.charsets.erase(found);
    }
    layout.charsets.insert(renamed.begin(), renamed.end());
    if (!plan.convert_charset.empty())
    {
      if (Utf8Charset(plan.convert_charset))
        for (auto &column : layout.charsets) column.second = TableLayout::kOtherLength;
      else
        for (const auto &name : text_columns(table)) layout.charsets[FoldName(name)] = plan.convert_charset;
    }
    for (const auto &column : plan.texts) layout.charsets[FoldName(column.first)] = column.second;
    if (!plan.collation.empty()) layout.collation = plan.collation;
    Set(table, std::move(layout));
  }
  for (const auto &rename : plan.renames)
  {
    const auto found = tables_.find(Key(rename.first));
    if (found == tables_.end())
    {
      tables_.erase(Key(rename.second));
      continue;
    }
    auto layout = std::move(found->second);
    tables_.erase(found);
    tables_[Key(rename.second)] = std::move(layout);
  }
  return Store() != before;
}

}
