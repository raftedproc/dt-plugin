#include "ddl.h"
#include "table_filter.h"

#include <algorithm>
#include <set>
#include <stdexcept>
#include <utility>
#include <vector>

namespace myduck::cdc
{
namespace
{
[[noreturn]] void Reject() { throw std::runtime_error("unsupported CDC DDL"); }

size_t Characters(const std::string &s)
{
  size_t count = 0;
  for (size_t i = 0; i < s.size(); ++count)
  {
    const unsigned char c = s[i];
    const size_t length = c < 0x80 ? 1 : c >= 0xc2 && c < 0xe0 ? 2 : c >= 0xe0 && c < 0xf0 ? 3 : 0;
    if (!length || length > s.size() - i) return 0;
    for (size_t k = 1; k < length; ++k) if ((static_cast<unsigned char>(s[i + k]) & 0xc0) != 0x80) return 0;
    const unsigned char next = length > 1 ? s[i + 1] : 0;
    if ((c == 0xe0 && next < 0xa0) || (c == 0xed && next >= 0xa0)) return 0;
    i += length;
  }
  return count;
}
[[noreturn]] void RejectName(const std::string &name, const std::string &reason)
{
  const bool shown = Characters(name) && std::none_of(name.begin(), name.end(), [](unsigned char c) { return c < 32 || c == 127; });
  throw std::runtime_error("unsupported CDC DDL: the name " + (shown ? "`" + name + "` " : std::string()) + reason);
}

bool Letter(char c) { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'); }
bool Digit(char c) { return c >= '0' && c <= '9'; }
bool High(char c) { return static_cast<unsigned char>(c) >= 0x80; }
bool Word(char c) { return Letter(c) || Digit(c) || c == '_' || c == '$' || High(c); }
std::string Upper(std::string s)
{
  for (char &c : s) if (c >= 'a' && c <= 'z') c -= 'a' - 'A';
  return s;
}
std::string Quote(const std::string &s, char quote = '`')
{
  std::string out(1, quote);
  for (char c : s) { out += c; if (c == quote) out += c; }
  return out + quote;
}
void ValidName(const std::string &s)
{
  if (s.empty() || s.size() > 64 || s.back() == ' ') Reject();
  for (unsigned char c : s)
    if (c < 32 || c > 126 || c == '\\' || c == '/' || c == '.' || c == '#')
      RejectName(s, "of a table, a database or a collation may have only ASCII characters, without \\ / . #");
}
void ValidColumn(const std::string &s)
{
  const size_t length = Characters(s);
  if (!length || length > 64 || s.back() == ' ') Reject();
  for (unsigned char c : s)
    if (c < 32 || c == 127 || c == '\\') RejectName(s, "has a control character or a backslash");
  if (Upper(s.substr(0, 5)) == "#MDB_") RejectName(s, "is reserved for the DuckDB engine");
}
void ValidDatabase(const std::string &s)
{
  ValidName(s);
  const auto name = Upper(s);
  if (name == "MYSQL" || name == "INFORMATION_SCHEMA" || name == "PERFORMANCE_SCHEMA" ||
      name == "SYS") Reject();
}

struct Token
{
  char kind;
  std::string text;
};
std::vector<Token> Lex(const std::string &s, bool utf8_names)
{
  const auto check = [&](const std::string &name) {
    if (utf8_names || std::none_of(name.begin(), name.end(), High)) return;
    RejectName({}, "has letters outside ASCII, and the client that ran the statement did not use UTF-8; take a new snapshot");
  };
  if (s.empty() || s.size() > 1024 * 1024) Reject();
  std::vector<Token> tokens;
  for (size_t i = 0; i < s.size();)
  {
    const unsigned char c = s[i];
    if (c == ' ' || c == '\t' || c == '\n' || c == '\r') { ++i; continue; }
    if (const size_t next = SkipComment(s, i); next != i) { i = next; continue; }
    if (c < 32 || c == 127) Reject();
    if (c == '`' || c == '\'')
    {
      const char quote = s[i++];
      std::string text;
      bool closed = false;
      while (i < s.size())
      {
        const unsigned char value = s[i++];
        if (quote == '\'' && High(value))
          throw std::runtime_error("unsupported CDC DDL: a text value has letters outside ASCII");
        if (quote == '\'' && (value < 32 || value > 126 || value == '\\')) Reject();
        if (value == quote)
        {
          if (i < s.size() && s[i] == quote) { ++i; text += quote; }
          else { closed = true; break; }
        }
        else text += value;
      }
      if (!closed) Reject();
      check(text);
      tokens.push_back({quote, std::move(text)});
    }
    else if (Letter(c) || c == '_' || c == '$' || High(c))
    {
      const size_t start = i++;
      while (i < s.size() && Word(s[i])) ++i;
      tokens.push_back({'w', s.substr(start, i - start)});
      check(tokens.back().text);
    }
    else if (Digit(c))
    {
      const size_t start = i++;
      while (i < s.size() && Digit(s[i])) ++i;
      tokens.push_back({'n', s.substr(start, i - start)});
    }
    else
    {
      if (c != '(' && c != ')' && c != ',' && c != '.' && c != '=' && c != '+' && c != '-') Reject();
      if (c == '-' && i + 1 < s.size() && s[i + 1] == '-') Reject();
      tokens.push_back({static_cast<char>(c), std::string(1, c)});
      ++i;
    }
    if (tokens.size() > 32768) Reject();
  }
  tokens.push_back({'e', ""});
  return tokens;
}

class Parser
{
  std::vector<Token> tokens;
  size_t pos = 0;
  const std::string &context;
  const std::string *allowed;
  const TableSelection *selection;
  std::set<std::string> columns, indexes;
  std::vector<std::string> references;
  bool primary = false;
  bool auto_increment = false;

  bool Is(const std::string &word) const
  {
    return tokens[pos].kind == 'w' && Upper(tokens[pos].text) == word;
  }
  bool Take(const std::string &word)
  {
    if (!Is(word)) return false;
    ++pos;
    return true;
  }
  bool Take(char c)
  {
    if (tokens[pos].kind != c) return false;
    ++pos;
    return true;
  }
  void Need(const std::string &s) { if (!Take(s)) Reject(); }
  void Need(char c) { if (!Take(c)) Reject(); }
  std::string Identifier()
  {
    if (tokens[pos].kind != 'w' && tokens[pos].kind != '`') Reject();
    std::string s = tokens[pos++].text;
    ValidName(s);
    return s;
  }
  std::string ColumnName()
  {
    if (tokens[pos].kind != 'w' && tokens[pos].kind != '`') Reject();
    std::string s = tokens[pos++].text;
    ValidColumn(s);
    return s;
  }
  TableKey Table()
  {
    std::string first = Identifier();
    if (Take('.'))
    {
      ValidDatabase(first);
      if (allowed && first != *allowed) Reject();
      return {std::move(first), Identifier()};
    }
    ValidDatabase(context);
    if (allowed && context != *allowed) Reject();
    return {context, std::move(first)};
  }
  std::string Target(const TableKey &table) const { return Quote(table.database) + "." + Quote(table.table); }
  unsigned Number(unsigned max)
  {
    if (tokens[pos].kind != 'n' || tokens[pos].text.size() > 6) Reject();
    unsigned n = 0;
    for (char c : tokens[pos++].text) { n = n * 10 + c - '0'; if (n > max) Reject(); }
    return n;
  }
  std::string Type(bool &integer)
  {
    if (tokens[pos].kind != 'w') Reject();
    std::string type = Upper(tokens[pos++].text), out = type;
    integer = type == "TINYINT" || type == "SMALLINT" || type == "MEDIUMINT" ||
              type == "INT" || type == "INTEGER" || type == "BIGINT";
    const bool decimal = type == "DECIMAL" || type == "NUMERIC";
    const bool floating = type == "FLOAT" || type == "DOUBLE";
    const bool chars = type == "CHAR" || type == "VARCHAR" || type == "BINARY" || type == "VARBINARY";
    const bool temporal = type == "DATETIME" || type == "TIME";
    const bool plain = type == "DATE" || type == "YEAR" || type == "BOOL" || type == "BOOLEAN" ||
        type == "TINYBLOB" || type == "BLOB" || type == "MEDIUMBLOB" || type == "LONGBLOB" ||
        type == "TINYTEXT" || type == "TEXT" || type == "MEDIUMTEXT" || type == "LONGTEXT";
    if (!integer && !decimal && !floating && !chars && !temporal && !plain) Reject();
    const bool params = Take('(');
    if (params)
    {
      const unsigned max = integer ? 255 : decimal ? 65 : temporal ? 6 :
          (type == "CHAR" || type == "BINARY") ? 255 : 65535;
      if (!integer && !decimal && !chars && !temporal) Reject();
      const unsigned n = Number(max);
      if (!temporal && n == 0) Reject();
      out += "(" + std::to_string(n);
      if (decimal && Take(','))
      {
        const unsigned scale = Number(30);
        if (scale > n) Reject();
        out += "," + std::to_string(scale);
      }
      Need(')');
      out += ")";
    }
    if (!params && (type == "VARCHAR" || type == "VARBINARY")) Reject();
    if (Take("UNSIGNED"))
    {
      if (!integer && !decimal && !floating) Reject();
      out += " UNSIGNED";
    }
    return out;
  }
  std::string Literal(bool &null)
  {
    null = Take("NULL");
    if (null) return "NULL";
    if (Take("TRUE")) return "TRUE";
    if (Take("FALSE")) return "FALSE";
    if (tokens[pos].kind == '\'') return Quote(tokens[pos++].text, '\'');
    std::string out;
    if (Take('-')) out = "-";
    else Take('+');
    if (tokens[pos].kind != 'n' || tokens[pos].text.size() > 65) Reject();
    out += tokens[pos++].text;
    if (Take('.'))
    {
      if (tokens[pos].kind != 'n' || tokens[pos].text.size() > 30) Reject();
      out += "." + tokens[pos++].text;
    }
    return out;
  }
  std::string Column(bool add)
  {
    const std::string name = ColumnName();
    if (!columns.insert(Upper(name)).second || columns.size() > 1024) Reject();
    bool integer = false;
    std::string out = Quote(name) + " " + Type(integer);
    bool not_null = false, null_seen = false, default_seen = false, default_null = false;
    bool inline_primary = false, increment_seen = false;
    for (;;)
    {
      if (Is("NOT") || Is("NULL"))
      {
        if (null_seen) Reject();
        null_seen = true;
        not_null = Take("NOT");
        Need("NULL");
        out += not_null ? " NOT NULL" : " NULL";
      }
      else if (Take("DEFAULT"))
      {
        if (default_seen) Reject();
        default_seen = true;
        out += " DEFAULT " + Literal(default_null);
      }
      else if (Take("AUTO_INCREMENT"))
      {
        if (add || auto_increment || !integer) Reject();
        auto_increment = increment_seen = true;
        out += " AUTO_INCREMENT";
      }
      else if (Take("PRIMARY"))
      {
        if (add || primary) Reject();
        Need("KEY");
        primary = inline_primary = true;
        out += " PRIMARY KEY";
      }
      else break;
    }
    if ((not_null && default_seen && default_null) ||
        (increment_seen && default_seen) || (inline_primary && null_seen && !not_null) ||
        (add && not_null && (!default_seen || default_null))) Reject();
    return out;
  }
  std::string Key(bool pk)
  {
    std::string out;
    if (pk)
    {
      if (primary) Reject();
      primary = true;
      Need("KEY");
      out = "PRIMARY KEY";
    }
    else
    {
      const auto name = ColumnName();
      if (Upper(name) == "PRIMARY" || !indexes.insert(Upper(name)).second) Reject();
      out = "KEY " + Quote(name);
    }
    Need('(');
    out += " (";
    std::set<std::string> seen;
    do
    {
      const auto name = ColumnName();
      if (!seen.insert(Upper(name)).second || seen.size() > 64) Reject();
      references.push_back(Upper(name));
      if (seen.size() > 1) out += ", ";
      out += Quote(name);
    } while (Take(','));
    Need(')');
    return out + ")";
  }
  std::string Create()
  {
    std::string out = " (";
    Need('(');
    size_t count = 0;
    do
    {
      if (++count > 2048) Reject();
      if (count > 1) out += ", ";
      if (Take("PRIMARY")) out += Key(true);
      else if (Take("KEY") || Take("INDEX")) out += Key(false);
      else if (Is("CONSTRAINT") || Is("FOREIGN") || Is("CHECK") || Is("UNIQUE")) Reject();
      else out += Column(false);
    } while (Take(','));
    Need(')');
    if (columns.empty()) Reject();
    for (const auto &ref : references)
      if (!columns.count(ref) && std::none_of(ref.begin(), ref.end(), High)) Reject();
    out += ") ENGINE=DuckDB";
    bool engine = false, charset = false, collate = false;
    while (tokens[pos].kind != 'e')
    {
      if (Take("ENGINE"))
      {
        if (engine) Reject();
        engine = true;
        Need('=');
        if (!Take("INNODB") && !Take("DUCKDB")) Reject();
      }
      else if (Take("DEFAULT"))
      {
        if (charset) Reject();
        charset = true;
        Need("CHARSET");
        Need('=');
        Need("UTF8MB4");
        out += " DEFAULT CHARSET=utf8mb4";
      }
      else if (Take("COLLATE"))
      {
        if (collate) Reject();
        collate = true;
        Take('=');
        out += " COLLATE=" + Quote(Identifier());
      }
      else Reject();
    }
    return out;
  }
public:
  Parser(const std::string &query, const std::string &def, const std::string *allowed,
         const TableSelection *selection, bool utf8_names)
      : tokens(Lex(query, utf8_names)), context(def), allowed(allowed), selection(selection) {}
  DdlPlan Run()
  {
    if (allowed) ValidDatabase(*allowed);
    DdlPlan plan;
    TableKey table, next;
    std::string prefix, suffix;
    if (Take("CREATE"))
    {
      plan.operation = "CREATE";
      Need("TABLE");
      prefix = "CREATE TABLE ";
      if (Take("IF")) { Need("NOT"); Need("EXISTS"); prefix += "IF NOT EXISTS "; }
      table = Table();
      suffix = Create();
    }
    else if (Take("DROP"))
    {
      plan.operation = "DROP";
      Need("TABLE");
      prefix = "DROP TABLE ";
      if (Take("IF")) { Need("EXISTS"); prefix += "IF EXISTS "; }
      table = Table();
    }
    else if (Take("RENAME"))
    {
      plan.operation = "RENAME";
      Need("TABLE");
      table = Table();
      Need("TO");
      next = Table();
      prefix = "RENAME TABLE ";
    }
    else if (Take("TRUNCATE"))
    {
      plan.operation = "TRUNCATE";
      Take("TABLE");
      table = Table();
      prefix = "TRUNCATE TABLE ";
    }
    else if (Take("ALTER"))
    {
      plan.operation = "ALTER";
      Need("TABLE");
      table = Table();
      prefix = "ALTER TABLE ";
      if (Take("ADD")) { Take("COLUMN"); suffix = " ADD COLUMN " + Column(true); }
      else if (Take("DROP"))
      {
        Take("COLUMN");
        if (Is("PRIMARY") || Is("KEY") || Is("INDEX") || Is("FOREIGN") || Is("CONSTRAINT") ||
            Is("CHECK") || Is("PARTITION")) Reject();
        suffix = " DROP COLUMN " + Quote(ColumnName());
      }
      else Reject();
    }
    else Reject();
    if (tokens[pos].kind != 'e') Reject();
    plan.database = table.database;
    plan.table = table.table;
    plan.new_database = next.database;
    plan.new_table = next.table;
    if (selection)
    {
      plan.selected = selection->Matches(table);
      if (plan.operation == "RENAME")
      {
        if (plan.selected != selection->Matches(next))
          throw std::runtime_error("CDC RENAME crosses table selection boundary");
        const bool same_schema = selection->CaseMode() ? Upper(table.database) == Upper(next.database) :
                                                        table.database == next.database;
        if (plan.selected && !same_schema)
          throw std::runtime_error("unsupported CDC cross-schema RENAME");
      }
    }
    plan.sql = prefix + Target(table) + suffix;
    if (plan.operation == "RENAME")
    {
      plan.sql += " TO " + Target(next);
      plan.renames.emplace_back(table, next);
    }
    return plan;
  }
};
}

size_t SkipComment(const std::string &s, size_t i)
{
  const auto at = [&](size_t offset) { return i + offset < s.size() ? s[i + offset] : ' '; };
  if (at(0) == '#' || (at(0) == '-' && at(1) == '-' && static_cast<unsigned char>(at(2)) <= ' '))
  {
    const size_t end = s.find('\n', i);
    return end == std::string::npos ? s.size() : end + 1;
  }
  if (at(0) != '/' || at(1) != '*' || at(2) == '!' || (at(2) == 'M' && at(3) == '!')) return i;
  const size_t end = s.find("*/", i + 2);
  if (end == std::string::npos) Reject();
  return end + 2;
}

DdlPlan PlanDdl(const std::string &query, const std::string &default_database,
                const std::string &allowed_database, bool utf8_names)
{
  return Parser(query, default_database, &allowed_database, nullptr, utf8_names).Run();
}

DdlPlan PlanFilteredDdl(const std::string &query, const std::string &default_database,
                        const TableSelection &selection, bool utf8_names)
{
  return Parser(query, default_database, nullptr, &selection, utf8_names).Run();
}
}
