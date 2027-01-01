#include "skip_ddl.h"
#include "ddl.h"

#include <initializer_list>
#include <stdexcept>
#include <utility>

namespace myduck::cdc
{
namespace
{
struct Unknown {};

constexpr uint64_t ANSI_QUOTES = 4, NO_BACKSLASH_ESCAPES = 1ULL << 20;

bool Digit(char c) { return c >= '0' && c <= '9'; }
bool Word(char c) { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || Digit(c) || c == '_' || c == '$'; }
std::string Upper(std::string text)
{
  for (char &c : text) if (c >= 'a' && c <= 'z') c -= 'a' - 'A';
  return text;
}

class Scan
{
  const std::string &query;
  size_t at = 0;
  bool versioned = false;
  const bool utf8_names;
  const uint64_t sql_mode;
  bool nameable = true;

  bool Named(char c) const { return Word(c) || (utf8_names && static_cast<unsigned char>(c) >= 0x80); }
  bool Refused(char c) const
  {
    const auto byte = static_cast<unsigned char>(c);
    return byte < 32 || byte == 127 || (byte > 127 && !utf8_names);
  }

  void Space()
  {
    for (;;)
    {
      while (at < query.size() && (query[at] == ' ' || (query[at] >= '\t' && query[at] <= '\r'))) ++at;
      if (versioned && query.compare(at, 2, "*/") == 0) { versioned = false; at += 2; continue; }
      if (!versioned && query.compare(at, 3, "/*!") == 0)
      {
        size_t end = at + 3;
        while (end < query.size() && Digit(query[end])) ++end;
        constexpr const char *always_run = "50700";
        if (end != at + 8 || query.compare(at + 3, 5, always_run) >= 0) throw Unknown();
        versioned = true;
        at = end;
        continue;
      }
      const size_t next = SkipComment(query, at);
      if (next == at) return;
      at = next;
    }
  }
  void Read()
  {
    Space();
    kind = 'e';
    text.clear();
    nameable = true;
    if (at == query.size()) return;
    const char c = query[at];
    if (Refused(c)) throw Unknown();
    if (c == '`' || c == '\'' || c == '"')
    {
      kind = c;
      const bool escapes = !(sql_mode & NO_BACKSLASH_ESCAPES) && (c == '\'' || (c == '"' && !(sql_mode & ANSI_QUOTES)));
      bool escaped = false, high = false;
      for (++at;; ++at)
      {
        if (at >= query.size()) throw Unknown();
        if (query[at] == c)
        {
          if (at + 1 >= query.size() || query[at + 1] != c) break;
          ++at;
        }
        else
        {
          high |= static_cast<unsigned char>(query[at]) >= 0x80;
          if (query[at] == '\\' || Refused(query[at])) nameable = false;
          if (query[at] == '\\' && escapes)
          {
            escaped = true;
            if (++at >= query.size()) throw Unknown();
          }
        }
        text += query[at];
      }
      if (high && !utf8_names && (escaped || c == '`')) throw Unknown();
      ++at;
      return;
    }
    if (Named(c))
    {
      kind = 'w';
      while (at < query.size() && Named(query[at])) text += query[at++];
      return;
    }
    kind = c;
    ++at;
  }

public:
  char kind = 'e';
  std::string text;

  Scan(const std::string &sql, bool utf8_names, uint64_t sql_mode)
      : query(sql), utf8_names(utf8_names), sql_mode(sql_mode) { Read(); }
  bool Is(const char *word) const { return kind == 'w' && Upper(text) == word; }
  bool Take(const char *word)
  {
    if (!Is(word)) return false;
    Read();
    return true;
  }
  bool Take(char c)
  {
    if (kind != c) return false;
    Read();
    return true;
  }
  std::string TakeOne(std::initializer_list<const char *> words)
  {
    for (const char *word : words) if (Take(word)) return word;
    return {};
  }
  void Need(const char *word) { if (!Take(word)) throw Unknown(); }
  void Need(char c) { if (!Take(c)) throw Unknown(); }
  std::string Name()
  {
    if ((kind != 'w' && kind != '`' && kind != '"') || !nameable) throw Unknown();
    auto name = std::move(text);
    Read();
    return name;
  }
  TableKey Table(const std::string &database)
  {
    auto first = Name();
    if (!Take('.')) return {database, std::move(first)};
    return {std::move(first), Name()};
  }
  void Account()
  {
    if (kind != 'w' && kind != '`' && kind != '"' && kind != '\'') throw Unknown();
    const bool current = Is("CURRENT_USER");
    Read();
    if (current && Take('(')) Need(')');
    if (kind != '@') return;
    if (at < query.size() && Word(query[at]))
    {
      while (at < query.size() && (Word(query[at]) || query[at] == '.' || query[at] == '-')) ++at;
      Read();
      return;
    }
    Read();
    if (kind != '`' && kind != '"' && kind != '\'') throw Unknown();
    Read();
  }
  void Next() { Read(); }
  bool Nameable() const { return nameable; }
};

void IfExists(Scan &scan)
{
  if (!scan.Take("IF")) return;
  scan.Take("NOT");
  scan.Need("EXISTS");
}

std::string Shown(const TableKey &table) { return table.database + (table.database.empty() ? "" : ".") + table.table; }

void RefusePrimary(const std::string &name)
{
  if (Upper(name) == "PRIMARY") throw Unknown();
}

void Index(Scan &scan)
{
  IfExists(scan);
  if (scan.kind != '(' && !scan.Is("USING") && !scan.Is("TYPE")) scan.Name();
  if (!scan.TakeOne({"USING", "TYPE"}).empty()) scan.Name();
  scan.Need('(');
  for (int depth = 1; depth; scan.Next())
  {
    if (scan.kind == '(') ++depth;
    else if (scan.kind == ')') --depth;
    else if (scan.kind != ',' && scan.kind != 'w' && ((scan.kind != '`' && scan.kind != '"') || !scan.Nameable()))
      throw Unknown();
  }
  while (scan.kind != 'e' && scan.kind != ',')
  {
    if (scan.Take("COMMENT"))
    {
      scan.Take('=');
      if (scan.kind != '\'' && scan.kind != '"') throw Unknown();
      scan.Next();
      continue;
    }
    if (scan.Take("NOT"))
    {
      scan.Need("IGNORED");
      continue;
    }
    if (scan.Take("IGNORED")) continue;
    if (scan.Take("WITH")) scan.Need("PARSER");
    else if (scan.TakeOne({"USING", "TYPE", "KEY_BLOCK_SIZE", "M", "DISTANCE"}).empty()) throw Unknown();
    scan.Take('=');
    scan.Name();
  }
}

void TableOptions(Scan &scan)
{
  do
  {
    const bool engine = scan.Is("ENGINE");
    if (scan.Take("COMMENT"))
    {
      scan.Take('=');
      if (scan.kind != '\'' && scan.kind != '"') throw Unknown();
      scan.Next();
      continue;
    }
    if (scan.TakeOne({"ENGINE", "ALGORITHM", "LOCK", "AUTO_INCREMENT", "ROW_FORMAT", "KEY_BLOCK_SIZE"}).empty())
      throw Unknown();
    scan.Take('=');
    if (scan.kind != 'w' || (engine && !scan.Is("INNODB"))) throw Unknown();
    scan.Next();
  } while (scan.kind != 'e' && scan.kind != ',');
}

void AlterTable(Scan &scan, SkippedDdl &out, const std::string &database)
{
  IfExists(scan);
  out.tables.push_back(scan.Table(database));
  out.what = "ALTER TABLE " + Shown(out.tables.back()) + " (only indexes or options)";
  if (scan.Take("WAIT")) scan.Next();
  else scan.Take("NOWAIT");
  do
  {
    if (scan.Take("ADD"))
    {
      const bool constraint = scan.Take("CONSTRAINT");
      if (constraint && !scan.Is("UNIQUE")) scan.Name();
      const auto kind = scan.TakeOne({"INDEX", "KEY", "UNIQUE", "FULLTEXT", "SPATIAL", "VECTOR"});
      if (kind.empty() || (constraint && kind != "UNIQUE")) throw Unknown();
      if (kind != "INDEX" && kind != "KEY" && scan.TakeOne({"INDEX", "KEY"}).empty() && kind == "VECTOR") throw Unknown();
      Index(scan);
    }
    else if (scan.Take("DROP"))
    {
      if (scan.TakeOne({"INDEX", "KEY"}).empty()) throw Unknown();
      IfExists(scan);
      RefusePrimary(scan.Name());
    }
    else if (scan.Take("RENAME"))
    {
      if (scan.TakeOne({"INDEX", "KEY"}).empty()) throw Unknown();
      IfExists(scan);
      RefusePrimary(scan.Name());
      scan.Need("TO");
      scan.Name();
    }
    else if (scan.Take("ALTER"))
    {
      if (scan.TakeOne({"INDEX", "KEY"}).empty()) throw Unknown();
      IfExists(scan);
      scan.Name();
      scan.Take("NOT");
      scan.Need("IGNORED");
    }
    else if (!scan.TakeOne({"ENABLE", "DISABLE"}).empty()) scan.Need("KEYS");
    else if (!scan.Take("FORCE")) TableOptions(scan);
  } while (scan.Take(','));
  if (scan.kind != 'e') throw Unknown();
}

SkippedDdl Classify(const std::string &query, const std::string &database, bool utf8_names, uint64_t sql_mode)
{
  Scan scan(query, utf8_names, sql_mode);
  SkippedDdl out;
  const auto account = scan.TakeOne({"GRANT", "REVOKE"});
  if (!account.empty())
  {
    out.what = account;
    return out;
  }
  if (scan.Take("FLUSH"))
  {
    out.what = "FLUSH";
    return out;
  }
  if (scan.Take("SET"))
  {
    if (scan.Take("DEFAULT")) scan.Need("ROLE");
    else scan.Need("PASSWORD");
    out.what = "SET PASSWORD or SET DEFAULT ROLE";
    return out;
  }
  const auto upkeep = scan.TakeOne({"ANALYZE", "OPTIMIZE"});
  if (!upkeep.empty())
  {
    if (scan.TakeOne({"TABLE", "TABLES"}).empty()) throw Unknown();
    out.what = upkeep + " TABLE";
    return out;
  }
  const auto verb = scan.TakeOne({"CREATE", "ALTER", "DROP", "RENAME"});
  if (verb.empty()) throw Unknown();
  out.what = verb + " ";
  const bool create = verb == "CREATE", alter = verb == "ALTER", drop = verb == "DROP";
  if (verb == "RENAME")
  {
    scan.Need("USER");
    out.what += "USER";
    return out;
  }
  bool replace = false;
  if (create && scan.Take("OR"))
  {
    scan.Need("REPLACE");
    replace = true;
  }
  const bool online = scan.Take("ONLINE");
  if (alter && scan.Take("TABLE"))
  {
    AlterTable(scan, out, database);
    return out;
  }
  const bool special = create && !scan.TakeOne({"UNIQUE", "FULLTEXT", "SPATIAL", "VECTOR"}).empty();
  if (!alter && scan.Take("INDEX"))
  {
    IfExists(scan);
    auto name = scan.Name();
    if (!scan.TakeOne({"USING", "TYPE"}).empty()) scan.Name();
    scan.Need("ON");
    out.tables.push_back(scan.Table(database));
    out.what += "INDEX " + name + " ON " + Shown(out.tables.back());
    if (drop || replace) RefusePrimary(name);
    return out;
  }
  if (online || special) throw Unknown();
  const auto person = scan.TakeOne({"USER", "ROLE"});
  if (!person.empty())
  {
    out.what += person;
    return out;
  }
  if (!drop)
  {
    if (scan.Take("ALGORITHM"))
    {
      scan.Need('=');
      scan.Name();
    }
    if (scan.Take("DEFINER"))
    {
      scan.Need('=');
      scan.Account();
    }
    if (scan.Take("SQL"))
    {
      scan.Need("SECURITY");
      scan.Name();
    }
    if (create) scan.Take("AGGREGATE");
  }
  auto object = scan.TakeOne({"VIEW", "TRIGGER", "PROCEDURE", "FUNCTION", "EVENT", "PACKAGE"});
  if (object.empty()) throw Unknown();
  if (scan.Take("BODY")) object += " BODY";
  IfExists(scan);
  out.what += object + " " + Shown(scan.Table(database));
  while (drop && object == "VIEW" && scan.Take(',')) out.what += ", " + Shown(scan.Table(database));
  out.changes_queries = object != "TRIGGER" && object != "EVENT";
  return out;
}
}

std::optional<SkippedDdl> SkipDdl(const std::string &query, const std::string &default_database, bool utf8_names,
                                  uint64_t sql_mode)
{
  try { return Classify(query, default_database, utf8_names, sql_mode); }
  catch (const Unknown &) { return std::nullopt; }
  catch (const std::runtime_error &) { return std::nullopt; }
}
}
