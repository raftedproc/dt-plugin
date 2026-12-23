#include "layout.h"
#include "ddl.h"
#include "names.h"

#include <algorithm>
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
  const auto total = [&] { return std::stoull("0" + Take(stored, offset)); };
  out.final_ = Take(stored, offset);
  for (auto count = total(); count; --count)
  {
    const auto domain = static_cast<uint32_t>(total());
    out.last_[domain] = total();
  }
  for (auto count = total(); count; --count)
  {
    auto database = Take(stored, offset);
    out.created_.emplace(std::move(database), Take(stored, offset));
  }
  for (auto count = std::stoul("0" + Take(stored, offset)); count; --count)
  {
    const auto name = Take(stored, offset);
    out.databases_[name] = Take(stored, offset);
  }
  for (auto count = std::stoul("0" + Take(stored, offset)); count; --count)
  {
    auto database = Take(stored, offset);
    out.sequences_.emplace(std::move(database), Take(stored, offset));
  }
  for (auto count = total(); count; --count)
  {
    auto database = Take(stored, offset);
    out.guessed_.emplace(std::move(database), Take(stored, offset));
  }
  for (auto count = total(); count; --count)
  {
    Columns columns;
    columns.first.database = Take(stored, offset);
    columns.first.table = Take(stored, offset);
    for (auto names = total(); names; --names) columns.second.push_back(Take(stored, offset));
    out.expected_.push_back(std::move(columns));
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
    const auto count = [&] { return std::stoul("0" + Take(stored, offset)); };
    table.versioned = Take(stored, offset) == "1";
    table.row_end = Take(stored, offset);
    for (auto names = count(); names; --names) table.compressed.insert(Take(stored, offset));
    auto &partitions = table.partitions;
    partitions.method = Take(stored, offset);
    partitions.expression = Take(stored, offset);
    partitions.count = static_cast<unsigned>(count());
    for (auto columns = count(); columns; --columns) partitions.columns.push_back(Take(stored, offset));
    for (auto parts = count(); parts; --parts)
    {
      partitions.parts.emplace_back(Take(stored, offset), DdlPartitions::Values());
      for (auto rows = count(); rows; --rows)
      {
        partitions.parts.back().second.emplace_back();
        for (auto values = count(); values; --values) partitions.parts.back().second.back().push_back(Take(stored, offset));
      }
    }
  }
  return out;
}

std::string Layouts::Store() const
{
  std::string out;
  Put(out, final_);
  Put(out, std::to_string(last_.size()));
  for (const auto &domain : last_)
  {
    Put(out, std::to_string(domain.first));
    Put(out, std::to_string(domain.second));
  }
  Put(out, std::to_string(created_.size()));
  for (const auto &table : created_)
  {
    Put(out, table.first);
    Put(out, table.second);
  }
  Put(out, std::to_string(databases_.size()));
  for (const auto &database : databases_)
  {
    Put(out, database.first);
    Put(out, database.second);
  }
  Put(out, std::to_string(sequences_.size()));
  for (const auto &sequence : sequences_)
  {
    Put(out, sequence.first);
    Put(out, sequence.second);
  }
  Put(out, std::to_string(guessed_.size()));
  for (const auto &table : guessed_)
  {
    Put(out, table.first);
    Put(out, table.second);
  }
  Put(out, std::to_string(expected_.size()));
  for (const auto &columns : expected_)
  {
    Put(out, columns.first.database);
    Put(out, columns.first.table);
    Put(out, std::to_string(columns.second.size()));
    for (const auto &name : columns.second) Put(out, name);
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
    Put(out, table.second.versioned ? "1" : "0");
    Put(out, table.second.row_end);
    Put(out, std::to_string(table.second.compressed.size()));
    for (const auto &name : table.second.compressed) Put(out, name);
    const auto &partitions = table.second.partitions;
    Put(out, partitions.method);
    Put(out, partitions.expression);
    Put(out, std::to_string(partitions.count));
    Put(out, std::to_string(partitions.columns.size()));
    for (const auto &column : partitions.columns) Put(out, column);
    Put(out, std::to_string(partitions.parts.size()));
    for (const auto &part : partitions.parts)
    {
      Put(out, part.first);
      Put(out, std::to_string(part.second.size()));
      for (const auto &values : part.second)
      {
        Put(out, std::to_string(values.size()));
        for (const auto &value : values) Put(out, value);
      }
    }
  }
  return out;
}

namespace
{
std::string Column(const std::string &name)
{
  std::string out = "`";
  for (char c : name) { out += c; if (c == '`') out += c; }
  return out + "`";
}

std::string RenameColumns(const std::string &expression, const std::map<std::string, std::string> &names)
{
  std::string out;
  for (size_t i = 0; i < expression.size();)
  {
    const char c = expression[i];
    const auto letter = [](char x) {
      return (x >= 'a' && x <= 'z') || (x >= 'A' && x <= 'Z') || (x >= '0' && x <= '9') || x == '_' || x == '$' || static_cast<unsigned char>(x) > 127;
    };
    const size_t start = i;
    std::string name;
    if (c == '\'' || c == '`')
    {
      for (++i; i < expression.size(); ++i)
      {
        if (expression[i] == c && (i + 1 == expression.size() || expression[i + 1] != c)) break;
        if (expression[i] == c) ++i;
        name += expression[i];
      }
      ++i;
      if (c == '\'') name.clear();
    }
    else if (letter(c))
    {
      while (i < expression.size() && letter(expression[i])) ++i;
      const size_t next = expression.find_first_not_of(' ', i);
      if (next == std::string::npos || expression[next] != '(') name = expression.substr(start, i - start);
    }
    else ++i;
    const auto found = name.empty() ? names.end() : names.find(FoldName(name));
    out += found == names.end() || found->second.empty() ? expression.substr(start, i - start) : Column(found->second);
  }
  return out;
}

std::string Less(const std::vector<std::string> &expressions, const std::vector<std::string> &values, size_t first = 0)
{
  if (first == expressions.size() || first == values.size()) return "FALSE";
  if (values[first] == "MAXVALUE") return "TRUE";
  const auto &expression = expressions[first], &value = values[first];
  std::string out = "(" + expression + " IS NULL OR " + expression + "<" + value + ")";
  if (first + 1 < expressions.size()) out = "(" + out + " OR (" + expression + "=" + value + " AND " + Less(expressions, values, first + 1) + "))";
  return out;
}

std::string In(const std::vector<std::string> &expressions, const DdlPartitions::Values &rows)
{
  std::string out;
  for (const auto &row : rows)
  {
    std::string match;
    for (size_t i = 0; i < expressions.size() && i < row.size(); ++i)
      match += (match.empty() ? "" : " AND ") + expressions[i] + (row[i] == "NULL" ? " IS NULL" : " IS NOT NULL AND " + expressions[i] + "=" + row[i]);
    out += (out.empty() ? "(" : " OR (") + match + ")";
  }
  return "(" + out + ")";
}
}

bool TableLayout::PartitionRows(const DdlPlan &plan, std::string &condition) const
{
  condition = "FALSE";
  if (plan.partition_change == "TRUNCATE" && plan.partition_names.empty())
  {
    condition = "TRUE";
    return true;
  }
  if (partitions.method == "SYSTEM_TIME")
  {
    std::string current = "pn";
    for (const auto &part : partitions.parts) if (part.second.size() == 1 && part.second[0].size() == 1 && part.second[0][0] == "CURRENT") current = part.first;
    if (plan.partition_change == "TRUNCATE")
      for (const auto &name : plan.partition_names) if (SameFolded(name, current)) condition = "TRUE";
    return true;
  }
  std::vector<std::string> expressions;
  for (const auto &column : partitions.columns) expressions.push_back(Column(column));
  if (expressions.empty()) expressions.push_back(partitions.expression);
  const bool range = partitions.method.compare(0, 5, "RANGE") == 0, list = partitions.method.compare(0, 4, "LIST") == 0,
             linear = partitions.method == "LINEAR HASH", hash = linear || partitions.method == "HASH";
  if (!range && !list && !hash) return false;
  for (const auto &name : plan.partition_names)
  {
    if (hash)
    {
      size_t place = partitions.count;
      if (name.size() < 7 && (name[0] == 'p' || name[0] == 'P') && name.size() > 1 && name.find_first_not_of("0123456789", 1) == std::string::npos)
        place = std::stoul(name.substr(1));
      for (size_t i = 0; i < partitions.parts.size(); ++i) if (SameFolded(partitions.parts[i].first, name)) place = i;
      if (place >= partitions.count || (!partitions.parts.empty() && place >= partitions.parts.size())) return false;
      if (linear)
      {
        unsigned mask = 1;
        while (mask < partitions.count) mask <<= 1;
        const auto part = [&](unsigned bits) { return "(" + partitions.expression + "&" + std::to_string(bits) + ")"; };
        condition += " OR COALESCE(CASE WHEN " + part(mask - 1) + ">=" + std::to_string(partitions.count) + " THEN " +
                     part((mask >> 1) - 1) + " ELSE " + part(mask - 1) + " END,0)=" + std::to_string(place);
      }
      else
      {
        const std::string count = std::to_string(partitions.count), &value = partitions.expression;
        condition += " OR COALESCE(CASE WHEN " + value + ">9223372036854775807 THEN (18446744073709551615-" + value + "+1)%" + count +
                     " ELSE ABS(" + value + "%" + count + ") END," + std::to_string((uint64_t(1) << 63) % partitions.count) + ")=" + std::to_string(place);
      }
      continue;
    }
    size_t place = 0;
    while (place < partitions.parts.size() && !SameFolded(partitions.parts[place].first, name)) ++place;
    if (place == partitions.parts.size())
    {
      if (plan.missing_partitions) continue;
      return false;
    }
    const auto &values = partitions.parts[place].second;
    if (values.empty()) return false;
    if (range)
      condition += " OR (" + Less(expressions, values[0]) +
                   (place && !partitions.parts[place - 1].second.empty() ? " AND NOT " + Less(expressions, partitions.parts[place - 1].second[0]) : "") + ")";
    else if (values[0][0] != "DEFAULT") condition += " OR " + In(expressions, values);
    else
    {
      DdlPartitions::Values others;
      for (const auto &part : partitions.parts)
        if (&part.second != &values) others.insert(others.end(), part.second.begin(), part.second.end());
      condition += " OR " + (others.empty() ? std::string("TRUE") : "NOT " + In(expressions, others));
    }
  }
  return true;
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
  const auto charset = CollationCharset(layout.collation);
  if (charset != "binary" && Utf8Charset(charset)) layout.collation.clear();
  for (auto column = layout.charsets.begin(); column != layout.charsets.end();)
    column = Utf8Charset(column->second) ? layout.charsets.erase(column) : std::next(column);
  if (layout.Ordinary()) tables_.erase(Key(table));
  else tables_[Key(table)] = std::move(layout);
}

void Layouts::ReadAt(const std::string &position)
{
  final_ = Store();
  created_.clear();
  last_.clear();
  for (size_t offset = 0; offset < position.size();)
  {
    const size_t end = std::min(position.find(',', offset), position.size());
    const size_t first = position.find('-', offset), second = position.find('-', first == std::string::npos ? first : first + 1);
    if (second == std::string::npos || second > end) throw std::runtime_error("DT: invalid position of the source");
    last_[static_cast<uint32_t>(std::stoull(position.substr(offset, first - offset)))] = std::stoull(position.substr(second + 1, end - second - 1));
    offset = end + 1;
  }
}

bool Layouts::Backlog(uint32_t domain, uint64_t sequence) const
{
  const auto found = last_.find(domain);
  return found != last_.end() && sequence <= found->second;
}

void Layouts::Finish()
{
  if (final_.empty()) return;
  auto settled = Load(final_, folded_);
  settled.last_ = last_;
  *this = std::move(settled);
}

bool Layouts::Follow(const DdlPlan &plan, bool exists, const TextColumns &text_columns)
{
  if (plan.backlog && final_.empty()) return false;
  const auto before = Store();
  const TableKey table{plan.database, plan.table};
  if (plan.backlog)
  {
    for (const auto &dropped : plan.dropped)
    {
      created_.erase(Key(dropped));
      guessed_.erase(Key(dropped));
    }
    if (plan.operation == "CREATE" && plan.selected && !exists)
    {
      const bool guessed = plan.like.table.empty() ? plan.default_collation : !Certain(plan.like, true) || Guessed(plan.like);
      created_.erase(Key(table));
      guessed_.erase(Key(table));
      if (guessed) guessed_.insert(Key(table));
      if (plan.like.table.empty() || Certain(plan.like, true)) created_.insert(Key(table));
    }
    for (const auto &rename : plan.renames)
    {
      if (created_.erase(Key(rename.first))) created_.insert(Key(rename.second));
      if (guessed_.erase(Key(rename.first))) guessed_.insert(Key(rename.second));
    }
  }
  for (const auto &dropped : plan.dropped) tables_.erase(Key(dropped));
  for (const auto &sequence : plan.dropped_sequences) sequences_.erase(Key(sequence));
  for (const auto &sequence : plan.new_sequences) sequences_.insert(Key(sequence));
  for (const auto &sequence : plan.renamed_sequences) if (sequences_.erase(Key(sequence.first))) sequences_.insert(Key(sequence.second));
  if (plan.DropsDatabase()) ForgetDatabase(plan.database);
  for (auto sequence = sequences_.begin(); sequence != sequences_.end();)
    sequence = plan.Drops({sequence->first, sequence->second}, folded_) ? sequences_.erase(sequence) : std::next(sequence);
  for (auto table_layout = tables_.begin(); table_layout != tables_.end();)
    table_layout = plan.Drops({table_layout->first.first, table_layout->first.second}, folded_) ? tables_.erase(table_layout) :
                                                                                                  std::next(table_layout);
  if ((plan.operation == "ALTER DATABASE" || (plan.operation == "CREATE DATABASE" && !(plan.if_exists && Database(plan.database)))) &&
      !plan.collation.empty())
    SetDatabase(plan.database, plan.collation);
  if (plan.operation == "CREATE" && plan.selected && !exists)
  {
    sequences_.erase(Key(table));
    TableLayout layout;
    const auto *like = plan.like.table.empty() ? nullptr : Find(plan.like);
    if (like) layout = *like;
    layout.collation = like ? layout.collation : plan.collation;
    for (const auto &column : plan.texts) layout.charsets[FoldName(column.first)] = column.second;
    if (!like) layout.partitions = plan.partitions;
    if (!like) layout.versioned = plan.versioning > 0;
    if (!like) layout.row_end = plan.row_end;
    for (const auto &name : plan.compressed) layout.compressed.insert(FoldName(name));
    Set(table, std::move(layout));
  }
  if (plan.operation == "ALTER" && plan.selected)
  {
    const auto *known = Find(table);
    TableLayout layout = known ? *known : TableLayout();
    std::map<std::string, std::string> names;
    for (const auto &changed : plan.changed)
    {
      names[FoldName(changed.first)] = FoldName(changed.second);
      if (!layout.row_end.empty() && SameFolded(layout.row_end, changed.first)) layout.row_end = changed.second;
    }
    for (const auto &dropped : plan.dropped_columns) names[FoldName(dropped)].clear();
    const auto moved = [&](const std::string &name) {
      const auto found = names.find(name);
      return found == names.end() ? name : found->second;
    };
    std::map<std::string, std::string> charsets;
    for (const auto &column : layout.charsets) if (!moved(column.first).empty()) charsets[moved(column.first)] = column.second;
    layout.charsets = std::move(charsets);
    std::set<std::string> compressed;
    for (const auto &column : layout.compressed) if (!moved(column).empty()) compressed.insert(moved(column));
    layout.compressed = std::move(compressed);
    if (plan.versioning) layout.versioned = plan.versioning > 0;
    if (!plan.row_end.empty()) layout.row_end = plan.row_end;
    if (!layout.versioned) layout.row_end.clear();
    if (!plan.convert_charset.empty())
    {
      if (Utf8Charset(plan.convert_charset))
        for (auto &column : layout.charsets) column.second = TableLayout::kOtherLength;
      else
        for (const auto &name : text_columns(table)) layout.charsets[FoldName(name)] = plan.convert_charset;
    }
    for (const auto &column : plan.texts) layout.charsets[FoldName(column.first)] = column.second;
    for (const auto &column : plan.texts) layout.compressed.erase(FoldName(column.first));
    for (const auto &name : plan.compressed) layout.compressed.insert(FoldName(name));
    if (!plan.collation.empty()) layout.collation = plan.collation;
    auto &partitions = layout.partitions;
    const auto &change = plan.partition_change;
    if (change != "SET")
    {
      partitions.expression = RenameColumns(partitions.expression, names);
      for (auto &column : partitions.columns) if (!moved(FoldName(column)).empty()) column = moved(FoldName(column));
    }
    if (change == "SET") partitions = plan.partitions;
    const auto named = [&](const std::string &name) {
      for (const auto &other : plan.partition_names) if (SameFolded(name, other)) return true;
      return false;
    };
    if (change == "DROP" || change == "REORGANIZE")
    {
      const auto place = std::find_if(partitions.parts.begin(), partitions.parts.end(), [&](const auto &part) { return named(part.first); });
      const auto index = place - partitions.parts.begin();
      partitions.parts.erase(std::remove_if(partitions.parts.begin(), partitions.parts.end(),
                                            [&](const auto &part) { return named(part.first); }), partitions.parts.end());
      partitions.parts.insert(partitions.parts.begin() + index, plan.partitions.parts.begin(), plan.partitions.parts.end());
    }
    if (change == "ADD")
    {
      for (const auto &part : plan.partitions.parts)
        if (std::none_of(partitions.parts.begin(), partitions.parts.end(),
                         [&](const auto &other) { return SameFolded(other.first, part.first); })) partitions.parts.push_back(part);
      if (!partitions.parts.empty())
        for (unsigned i = 0; i < plan.partitions.count; ++i) partitions.parts.emplace_back("p" + std::to_string(partitions.count + i), DdlPartitions::Values());
      partitions.count += plan.partitions.count ? plan.partitions.count : static_cast<unsigned>(plan.partitions.parts.size());
    }
    if (change == "COALESCE")
    {
      partitions.count -= std::min(partitions.count, plan.partitions.count);
      if (partitions.parts.size() > partitions.count) partitions.parts.resize(partitions.count);
    }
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
