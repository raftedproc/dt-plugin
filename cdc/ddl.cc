#include "ddl.h"
#include "table_filter.h"

#include <algorithm>
#include <initializer_list>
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
bool SystemDatabase(const std::string &s)
{
  const auto name = Upper(s);
  return name == "MYSQL" || name == "INFORMATION_SCHEMA" || name == "PERFORMANCE_SCHEMA" || name == "SYS";
}

struct Token
{
  char kind;
  std::string text;
};

std::string TextValue(const std::string &s, size_t &i, bool escapes)
{
  const char quote = s[i++];
  std::string text;
  for (;; ++i)
  {
    if (i >= s.size()) Reject();
    if (s[i] == quote)
    {
      if (i + 1 >= s.size() || s[i + 1] != quote) break;
      text += s[++i];
    }
    else if (s[i] == '\\' && escapes)
    {
      if (++i >= s.size()) Reject();
      switch (s[i])
      {
      case 'n': text += '\n'; break;
      case 't': text += '\t'; break;
      case 'r': text += '\r'; break;
      case 'b': text += '\b'; break;
      case 'Z': text += '\032'; break;
      case '0': text += '\0'; break;
      case '%': case '_': text += '\\'; text += s[i]; break;
      default: text += s[i];
      }
    }
    else text += s[i];
  }
  ++i;
  return text;
}

size_t VersionedComment(const std::string &s, size_t i)
{
  const bool maria = s.compare(i, 4, "/*M!") == 0;
  if (!maria && s.compare(i, 3, "/*!") != 0) return i;
  size_t at = i + (maria ? 4 : 3);
  const size_t digits = at;
  while (at < s.size() && at - digits < 6 && Digit(s[at])) ++at;
  constexpr int first_foreign = 50700, last_foreign = 99999, oldest_source = 110000;
  const int version = at == digits ? 0 : std::stoi(s.substr(digits, at - digits));
  if (!maria && version >= first_foreign && version <= last_foreign)
  {
    const size_t end = s.find("*/", at);
    return end == std::string::npos ? 0 : end + 2;
  }
  return version < oldest_source ? at : 0;
}

std::vector<Token> Lex(const std::string &s, const DdlSource &source)
{
  const auto check = [&](const std::string &text) {
    if (source.utf8_names || std::none_of(text.begin(), text.end(), High)) return;
    RejectName({}, "has letters outside ASCII, and the client that ran the statement did not use UTF-8; take a new snapshot");
  };
  if (s.empty() || s.size() > 1024 * 1024 || s.find('\0') != std::string::npos) Reject();
  const bool escapes = !(source.sql_mode & kNoBackslashEscapes);
  constexpr uint64_t ansi_quotes = 4;
  std::vector<Token> tokens;
  bool versioned = false;
  for (size_t i = 0; i < s.size();)
  {
    const char c = s[i];
    if (c == ' ' || (c >= '\t' && c <= '\r')) { ++i; continue; }
    if (versioned && s.compare(i, 2, "*/") == 0) { versioned = false; i += 2; continue; }
    if (const size_t next = VersionedComment(s, i); next != i && !versioned)
    {
      if (next == 0) Reject();
      versioned = s.compare(next - 2, 2, "*/") != 0;
      i = next;
      continue;
    }
    if (const size_t next = SkipComment(s, i); next != i) { i = next; continue; }
    if (static_cast<unsigned char>(c) < 32 || c == 127) Reject();
    const size_t start = i;
    const char following = i + 1 < s.size() ? s[i + 1] : ' ';
    Token token{c, {}};
    if (c == '`' || (c == '"' && (source.sql_mode & ansi_quotes)))
    {
      token = {'`', TextValue(s, i, false)};
      check(token.text);
    }
    else if (c == '\'' || c == '"')
    {
      token = {'\'', TextValue(s, i, escapes)};
      check(token.text);
    }
    else if (following == '\'' && (c == 'x' || c == 'X' || c == 'b' || c == 'B'))
    {
      ++i;
      const auto digits = TextValue(s, i, false);
      if (digits.find_first_not_of("0123456789abcdefABCDEF") != std::string::npos) Reject();
      token = {'l', std::string(1, c) + "'" + digits + "'"};
    }
    else if (Word(c))
    {
      while (i < s.size() && Word(s[i])) ++i;
      token = {'w', s.substr(start, i - start)};
      if (token.text.find_first_not_of("0123456789") == std::string::npos) token.kind = 'n';
      check(token.text);
    }
    else token.text = std::string(1, s[i++]);
    tokens.push_back(std::move(token));
    if (tokens.size() > 32768) Reject();
  }
  if (versioned) Reject();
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
  const DdlSource &source;
  DdlPlan plan;
  TableKey current;
  std::set<std::string> keyed;
  std::string increment, increment_key;
  bool added_increment = false, computed = false, column_text = false, column_charset = false, moved = false;
  std::string refused;

  bool Is(const char *word, size_t ahead = 0) const
  {
    const auto &token = tokens[std::min(pos + ahead, tokens.size() - 1)];
    return token.kind == 'w' && Upper(token.text) == word;
  }
  bool Kind(char kind, size_t ahead = 0) const { return tokens[std::min(pos + ahead, tokens.size() - 1)].kind == kind; }
  bool Take(const char *word)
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
  std::string TakeOne(std::initializer_list<const char *> words)
  {
    for (const char *word : words) if (Take(word)) return word;
    return {};
  }
  [[noreturn]] void Unsupported(const std::string &what) const
  {
    throw std::runtime_error("unsupported CDC DDL" + (current.table.empty() ? std::string() :
                             " of " + current.database + "." + current.table) + ": " + what);
  }
  [[noreturn]] void Unexpected() const
  {
    const auto &token = tokens[pos];
    if (token.kind == 'e') Unsupported("the statement ends too early");
    Unsupported("not understood at " + (token.kind == '\'' ? std::string("a text value") : token.text.substr(0, 64)));
  }
  void Need(const char *word) { if (!Take(word)) Unexpected(); }
  void Need(char c) { if (!Take(c)) Unexpected(); }
  std::string Name()
  {
    if (tokens[pos].kind != 'w' && tokens[pos].kind != '`') Unexpected();
    std::string s = tokens[pos++].text;
    if (s.empty()) Unexpected();
    return s;
  }
  std::string Identifier()
  {
    std::string s = Name();
    ValidName(s);
    return s;
  }
  std::string ColumnName()
  {
    if (tokens[pos].kind != 'w' && tokens[pos].kind != '`') Unexpected();
    std::string s = tokens[pos++].text;
    ValidColumn(s);
    return s;
  }
  std::string Text()
  {
    if (tokens[pos].kind != '\'') Unexpected();
    std::string s = tokens[pos++].text;
    while (tokens[pos].kind == '\'') s += tokens[pos++].text;
    return s;
  }
  std::string Literal(const std::string &text) const { return Quote(text, '\''); }
  void SkipBalanced()
  {
    Need('(');
    for (size_t depth = 1; depth; ++pos)
    {
      if (Kind('e') || Kind(';')) Unexpected();
      if (Kind('(')) ++depth;
      if (Kind(')')) --depth;
    }
  }
  bool SameName(const std::string &a, const std::string &b) const
  {
    return source.folded || (selection && selection->CaseMode()) ? Upper(a) == Upper(b) : a == b;
  }
  TableKey Qualified()
  {
    std::string first = Name();
    if (Take('.')) return {std::move(first), Name()};
    if (context.empty()) Unexpected();
    return {context, std::move(first)};
  }
  bool Selected(const TableKey &table) const
  {
    if (SystemDatabase(table.database)) return false;
    const bool selected = selection ? selection->Matches(table) : SameName(table.database, *allowed);
    if (selected)
    {
      ValidName(table.database);
      ValidName(table.table);
    }
    return selected;
  }
  TableKey Table()
  {
    current = {};
    current = Qualified();
    return current;
  }
  std::string Target(const TableKey &table) const { return Quote(table.database) + "." + Quote(table.table); }
  bool IfExists()
  {
    if (!Is("IF")) return false;
    ++pos;
    Take("NOT");
    Need("EXISTS");
    return true;
  }

  bool CharsetWord()
  {
    if (Take("CHARSET")) return true;
    if (!(Is("CHARACTER") || Is("CHAR")) || !Is("SET", 1)) return false;
    pos += 2;
    return true;
  }
  std::string Charset()
  {
    Take('=');
    if (!Kind('w') && !Kind('\'') && !Kind('`')) Unexpected();
    std::string name = tokens[pos++].text;
    for (char &c : name) if (c >= 'A' && c <= 'Z') c += 'a' - 'A';
    if (name != "utf8mb4" && name != "utf8mb3" && name != "utf8" && name != "ascii" && name != "binary")
      Unsupported("the character set " + name);
    return name;
  }
  std::string Collation()
  {
    Take('=');
    std::string name = Kind('\'') ? Text() : Identifier();
    ValidName(name);
    return name;
  }
  static bool Stored(const std::string &collation)
  {
    const auto name = Upper(collation);
    if (name == "BINARY") return true;
    for (const char *start : {"UTF8MB4_", "UTF8MB3_", "UTF8_", "ASCII_", "UCA1400_"})
      if (name.rfind(start, 0) == 0) return true;
    return false;
  }
  std::string ColumnCollation()
  {
    const auto name = Collation();
    if (!Stored(name)) Unsupported("the collation " + name);
    return name;
  }

  struct Column
  {
    std::string name, sql;
    bool not_null = false, has_default = false, primary = false, increments = false;
  };
  static bool Now(const std::string &word)
  {
    return word == "CURRENT_TIMESTAMP" || word == "NOW" || word == "LOCALTIME" || word == "LOCALTIMESTAMP";
  }
  std::string Precision()
  {
    if (!Take('(')) return {};
    std::string out = "(";
    if (Kind('n')) out += tokens[pos++].text;
    Need(')');
    return out + ")";
  }
  std::string Default()
  {
    if (Kind('\'')) return Literal(Text());
    if (Kind('l')) return tokens[pos++].text;
    if (Kind('n') || Kind('-') || Kind('+') || Kind('.'))
    {
      std::string out;
      if (Take('-')) out = "-";
      else Take('+');
      while (Kind('n') || Kind('.') || (Kind('w') && Digit(tokens[pos].text[0])) ||
             ((Kind('-') || Kind('+')) && !out.empty() && (out.back() == 'e' || out.back() == 'E')))
        out += tokens[pos++].text;
      if (out.empty() || out == "-") Unexpected();
      return out;
    }
    const bool wrapped = Kind('(') && Is("CURRENT_TIMESTAMP", 1);
    if (wrapped) ++pos;
    if (!Kind('w')) Unsupported("a computed DEFAULT");
    const auto word = Upper(tokens[pos].text);
    if (word == "NULL" || word == "TRUE" || word == "FALSE") { ++pos; return word; }
    if (!Now(word)) Unsupported("a computed DEFAULT " + tokens[pos].text);
    ++pos;
    plan.times = true;
    plan.session_default = true;
    std::string out = "CURRENT_TIMESTAMP" + Precision();
    if (wrapped) Need(')');
    return out;
  }
  std::string Type()
  {
    if (!Kind('w')) Unexpected();
    std::string type = Upper(tokens[pos++].text), out = type;
    if (type == "DOUBLE") Take("PRECISION");
    if (type == "CHARACTER") type = out = "CHAR";
    if (type == "CHAR" && Take("VARYING")) type = out = "VARCHAR";
    const auto in = [&](std::initializer_list<const char *> names) {
      for (const char *name : names) if (type == name) return true;
      return false;
    };
    const bool number = in({"TINYINT", "SMALLINT", "MEDIUMINT", "INT", "INTEGER", "BIGINT", "DECIMAL", "NUMERIC", "DEC",
                            "FIXED", "FLOAT", "DOUBLE", "REAL"});
    const bool list = in({"ENUM", "SET"});
    column_text = list || in({"CHAR", "VARCHAR", "TINYTEXT", "TEXT", "MEDIUMTEXT", "LONGTEXT"});
    if (!number && !column_text && !in({"BINARY", "VARBINARY", "TINYBLOB", "BLOB", "MEDIUMBLOB", "LONGBLOB", "DATE", "YEAR",
                                        "TIME", "DATETIME", "TIMESTAMP", "BOOL", "BOOLEAN", "BIT", "JSON", "UUID"}))
      Unsupported("the type " + type);
    if (type == "JSON") return "LONGTEXT CHARACTER SET utf8mb4 COLLATE `utf8mb4_bin`";
    plan.times |= type == "TIMESTAMP";
    if (Take('('))
    {
      out += '(';
      for (bool first = true; first || Take(','); first = false)
      {
        if (!first) out += ',';
        if (list) out += Literal(Text());
        else if (Kind('n')) out += tokens[pos++].text;
        else Unexpected();
      }
      Need(')');
      out += ')';
    }
    else if (list || type == "VARCHAR" || type == "VARBINARY") Unexpected();
    if (number)
      for (;;)
      {
        if (Take("UNSIGNED")) out += " UNSIGNED";
        else if (Take("ZEROFILL")) out += " ZEROFILL";
        else if (!Take("SIGNED")) break;
      }
    return out;
  }
  void CheckClause()
  {
    Need("CHECK");
    SkipBalanced();
  }
  void ForeignKey()
  {
    Qualified();
    if (Kind('(')) SkipBalanced();
    for (;;)
    {
      if (Take("MATCH")) { ++pos; continue; }
      if (!Take("ON")) return;
      if (TakeOne({"DELETE", "UPDATE"}).empty()) Unexpected();
      if (Take("NO")) Need("ACTION");
      else if (!Take("RESTRICT"))
        Unsupported("a FOREIGN KEY with CASCADE or SET NULL made by DDL, whose changes of rows are not in the log");
    }
  }
  Column Definition()
  {
    Column out;
    out.name = ColumnName();
    out.sql = Quote(out.name) + " " + Type();
    column_charset = false;
    bool nullable = false;
    for (;;)
    {
      if (column_text && CharsetWord())
      {
        out.sql += " CHARACTER SET " + Charset();
        column_charset = true;
      }
      else if (column_text && Take("COLLATE"))
      {
        out.sql += " COLLATE " + Quote(ColumnCollation());
        column_charset = true;
      }
      else if (Is("NOT") && Is("NULL", 1))
      {
        pos += 2;
        out.not_null = true;
        out.sql += " NOT NULL";
      }
      else if (Take("NULL"))
      {
        nullable = true;
        out.sql += " NULL";
      }
      else if (Take("DEFAULT"))
      {
        const auto value = Default();
        out.has_default = value != "NULL";
        out.sql += " DEFAULT " + value;
      }
      else if (Is("ON") && Is("UPDATE", 1))
      {
        pos += 2;
        if (!Kind('w') || !Now(Upper(tokens[pos].text))) Unexpected();
        ++pos;
        plan.session_default = true;
        out.sql += " ON UPDATE CURRENT_TIMESTAMP" + Precision();
      }
      else if (Take("AUTO_INCREMENT"))
      {
        out.increments = true;
        out.sql += " AUTO_INCREMENT";
      }
      else if (Take("PRIMARY") || Is("KEY"))
      {
        Take("KEY");
        out.primary = true;
        out.sql += " PRIMARY KEY";
      }
      else if (Take("UNIQUE"))
      {
        Take("KEY");
        increment_key = Upper(out.name);
      }
      else if (Take("COMMENT")) out.sql += " COMMENT " + Literal(Text());
      else if (Is("CHECK")) CheckClause();
      else if (Take("CONSTRAINT"))
      {
        if (!Is("CHECK")) ColumnName();
        CheckClause();
      }
      else if (Take("REFERENCES")) ForeignKey();
      else if (Is("GENERATED") || Is("AS")) Unsupported("generated columns");
      else if (Is("INVISIBLE")) Unsupported("invisible columns");
      else if (Is("COMPRESSED")) Unsupported("compressed columns");
      else if (Is("WITH") || Is("WITHOUT")) Unsupported("system versioning");
      else break;
    }
    if (Upper(out.sql).find("` TIMESTAMP") != std::string::npos &&
        (out.has_default || out.not_null || (!source.explicit_timestamp && !nullable)))
      plan.session_default = true;
    if (out.primary) keyed.insert(Upper(out.name));
    if (out.increments) increment = out.name;
    return out;
  }

  std::vector<std::string> KeyParts(std::string &sql)
  {
    std::vector<std::string> names;
    if (!TakeOne({"USING", "TYPE"}).empty()) ++pos;
    Need('(');
    sql = "(";
    do
    {
      names.push_back(ColumnName());
      sql += (names.size() > 1 ? ", " : "") + Quote(names.back());
      if (Take('('))
      {
        if (!Kind('n')) Unexpected();
        sql += "(" + tokens[pos++].text + ")";
        Need(')');
      }
      TakeOne({"ASC", "DESC"});
    } while (Take(','));
    Need(')');
    sql += ")";
    for (;;)
    {
      if (Take("COMMENT")) { Take('='); Text(); }
      else if (Take("NOT")) Need("IGNORED");
      else if (Take("IGNORED") || Take("VISIBLE") || Take("INVISIBLE")) {}
      else if (Take("WITH")) { Need("PARSER"); ++pos; }
      else if (!TakeOne({"USING", "TYPE"}).empty()) ++pos;
      else if (Take("KEY_BLOCK_SIZE")) { Take('='); ++pos; }
      else return names;
    }
  }
  bool KeyClause() const
  {
    for (const char *word : {"PRIMARY", "KEY", "INDEX", "UNIQUE", "FULLTEXT", "SPATIAL", "VECTOR", "CONSTRAINT", "FOREIGN", "CHECK"})
      if (Is(word) && (!Is("VECTOR") || Is("KEY", 1) || Is("INDEX", 1))) return true;
    return false;
  }
  std::string TableKeySql()
  {
    std::string parts;
    if (Take("CONSTRAINT") && !Is("PRIMARY") && !Is("UNIQUE") && !Is("FOREIGN") && !Is("CHECK")) ColumnName();
    if (Take("PRIMARY"))
    {
      Need("KEY");
      if (!Kind('(') && !Is("USING") && !Is("TYPE")) ColumnName();
      for (const auto &name : KeyParts(parts)) keyed.insert(Upper(name));
      return "PRIMARY KEY " + parts;
    }
    if (Take("FOREIGN"))
    {
      Need("KEY");
      if (IfExists()) Unsupported("IF NOT EXISTS in a FOREIGN KEY");
      if (!Kind('(')) ColumnName();
      SkipBalanced();
      Need("REFERENCES");
      ForeignKey();
      return {};
    }
    if (Is("CHECK"))
    {
      CheckClause();
      return {};
    }
    const bool plain = Is("KEY") || Is("INDEX"), unique = Is("UNIQUE");
    if (TakeOne({"KEY", "INDEX", "UNIQUE", "FULLTEXT", "SPATIAL", "VECTOR"}).empty()) Unexpected();
    if (!plain) TakeOne({"KEY", "INDEX"});
    IfExists();
    std::string key;
    if (!Kind('(') && !Is("USING") && !Is("TYPE")) key = ColumnName();
    const auto names = KeyParts(parts);
    if (unique) increment_key = Upper(names.front());
    if (!plain) return {};
    keyed.insert(Upper(names.front()));
    return "KEY " + (key.empty() ? "" : Quote(key) + " ") + parts;
  }

  bool TableOption(std::string &comment, std::string &charset, std::string &collate)
  {
    if (Is("DEFAULT") && (Is("CHARSET", 1) || Is("CHARACTER", 1) || Is("CHAR", 1) || Is("COLLATE", 1))) ++pos;
    if (CharsetWord()) { charset = Charset(); return true; }
    if (Take("COLLATE")) { collate = Collation(); return true; }
    if (Take("ENGINE"))
    {
      Take('=');
      if (!Kind('w') && !Kind('\'') && !Kind('`')) Unexpected();
      const auto engine = Upper(tokens[pos].text);
      if (engine != "INNODB" && engine != "DUCKDB") Unsupported("the storage engine " + tokens[pos].text);
      ++pos;
      return true;
    }
    if (Take("COMMENT"))
    {
      Take('=');
      comment = " COMMENT=" + Literal(Text());
      return true;
    }
    if (Is("WITH") && Is("SYSTEM", 1)) Unsupported("system versioning");
    for (const char *name : {"AUTO_INCREMENT", "ROW_FORMAT", "KEY_BLOCK_SIZE", "MAX_ROWS", "MIN_ROWS", "AVG_ROW_LENGTH",
                             "PACK_KEYS", "STATS_AUTO_RECALC", "STATS_PERSISTENT", "STATS_SAMPLE_PAGES", "CHECKSUM",
                             "PAGE_CHECKSUM", "TRANSACTIONAL"})
      if (Take(name))
      {
        Take('=');
        if (Kind('e') || Kind(',')) Unexpected();
        ++pos;
        return true;
      }
    return false;
  }

  void Create()
  {
    if (Take("IF")) { Need("NOT"); Need("EXISTS"); plan.if_exists = true; }
    const auto table = Table();
    plan.database = table.database;
    plan.table = table.table;
    plan.selected = Selected(table);
    if (!plan.selected) return;
    const bool wrapped = Kind('(') && Is("LIKE", 1);
    if (wrapped) ++pos;
    if (Take("LIKE"))
    {
      plan.like = Qualified();
      if (wrapped) Need(')');
      if (!Kind('e')) Unexpected();
      if (!Selected(plan.like))
        Unsupported("it is LIKE " + plan.like.database + "." + plan.like.table + ", which is not transferred");
      plan.body = " LIKE " + Target(plan.like);
      plan.times = true;
      return;
    }
    if (!Kind('(')) Unsupported(Is("AS") || Is("SELECT") ? "CREATE TABLE ... SELECT" : "a table without a list of columns");
    ++pos;
    std::string out = " (";
    size_t count = 0, columns = 0;
    do
    {
      if (Is("PERIOD") && Is("FOR", 1)) Unsupported("periods");
      std::string item;
      if (KeyClause()) item = TableKeySql();
      else
      {
        item = Definition().sql;
        ++columns;
      }
      if (!item.empty()) out += (count++ ? ", " : "") + item;
    } while (Take(','));
    Need(')');
    if (!columns) Unexpected();
    if (!increment.empty() && !keyed.count(Upper(increment)))
    {
      if (increment_key != Upper(increment)) Unsupported("AUTO_INCREMENT without a key");
      out += ", KEY " + Quote(increment) + " (" + Quote(increment) + ")";
    }
    out += ") ENGINE=DuckDB";
    std::string comment, charset, collate;
    while (!Kind('e'))
    {
      Take(',');
      if (Is("PARTITION")) Unsupported("partitioned tables");
      if (Is("AS") || Is("SELECT") || Is("IGNORE") || Is("REPLACE")) Unsupported("CREATE TABLE ... SELECT");
      if (!TableOption(comment, charset, collate)) Unexpected();
    }
    if (collate.empty())
    {
      if (charset.empty())
      {
        plan.needs_database_collation = source.database_collation.empty();
        collate = source.database_collation;
        if (!Stored(collate)) collate.clear();
      }
      else if (charset == "utf8mb4")
      {
        plan.needs_utf8mb4_collation = source.utf8mb4_collation.empty();
        collate = source.utf8mb4_collation;
      }
    }
    if (!charset.empty()) out += " DEFAULT CHARSET=" + charset;
    if (!collate.empty()) out += " COLLATE=" + Quote(collate);
    plan.body = out + comment;
  }

  void AddColumn(std::vector<std::string> &out, const std::string &condition)
  {
    auto column = Definition();
    if (column.increments) Unsupported("a new AUTO_INCREMENT column `" + column.name + "`, whose numbers are not in the log");
    if (column.primary && !column.has_default)
      Unsupported("a new PRIMARY KEY column `" + column.name + "`, whose values are not in the log");
    computed |= column.not_null && !column.has_default;
    computed |= column.primary || plan.times;
    out.push_back("ADD COLUMN " + condition + column.sql);
  }
  std::string Place()
  {
    if (Take("FIRST")) return " FIRST";
    if (Take("AFTER")) return " AFTER " + Quote(ColumnName());
    return {};
  }
  std::string Condition()
  {
    if (!Take("IF")) return {};
    const bool negated = Take("NOT");
    Need("EXISTS");
    return negated ? "IF NOT EXISTS " : "IF EXISTS ";
  }
  bool AlterClause(std::vector<std::string> &out, std::string &rename)
  {
    if (Take("ADD"))
    {
      if (Is("PARTITION")) Unsupported("partition changes");
      if (Is("SYSTEM") && Is("VERSIONING", 1)) Unsupported("system versioning");
      if (Is("PERIOD") && Is("FOR", 1)) Unsupported("periods");
      if (KeyClause())
      {
        const auto key = TableKeySql();
        if (key.rfind("PRIMARY", 0) == 0) out.push_back("ADD " + key);
        return key.rfind("PRIMARY", 0) == 0;
      }
      Take("COLUMN");
      const auto condition = Condition();
      if (Take('('))
      {
        do AddColumn(out, condition); while (Take(','));
        Need(')');
        return true;
      }
      AddColumn(out, condition);
      const auto place = Place();
      moved |= !place.empty();
      out.back() += place;
      return true;
    }
    if (Take("DROP"))
    {
      if (Take("PRIMARY"))
      {
        Need("KEY");
        out.push_back("DROP PRIMARY KEY");
        return true;
      }
      if (Is("KEY") || Is("INDEX") || Is("CONSTRAINT"))
      {
        const bool constraint = Is("CONSTRAINT");
        ++pos;
        IfExists();
        const auto name = ColumnName();
        plan.drops_keys |= constraint;
        if (Upper(name) != "PRIMARY") return false;
        out.push_back("DROP PRIMARY KEY");
        return true;
      }
      if (Take("FOREIGN"))
      {
        Need("KEY");
        IfExists();
        ColumnName();
        plan.drops_keys = true;
        return false;
      }
      if (Is("PARTITION")) Unsupported("partition changes, which remove rows without a record of them");
      if (Is("SYSTEM") && Is("VERSIONING", 1)) Unsupported("system versioning");
      if (Is("PERIOD") && Is("FOR", 1)) Unsupported("periods");
      Take("COLUMN");
      const auto condition = Condition();
      out.push_back("DROP COLUMN " + condition + Quote(ColumnName()));
      TakeOne({"RESTRICT", "CASCADE"});
      return true;
    }
    if (Is("MODIFY") || Is("CHANGE"))
    {
      const bool change = Upper(tokens[pos++].text) == "CHANGE";
      Take("COLUMN");
      const auto condition = Condition();
      const auto old = change ? ColumnName() : std::string();
      const auto column = Definition();
      plan.renames_columns |= change && Upper(old) != Upper(column.name);
      computed = true;
      out.push_back((change ? "CHANGE COLUMN " + condition + Quote(old) + " " : "MODIFY COLUMN " + condition) + column.sql + Place());
      return true;
    }
    if (Take("RENAME"))
    {
      if (Take("COLUMN"))
      {
        const auto condition = Condition();
        const auto from = ColumnName();
        Need("TO");
        const auto to = ColumnName();
        plan.renames_columns = true;
        out.push_back("RENAME COLUMN " + condition + Quote(from) + " TO " + Quote(to));
        return true;
      }
      if (!TakeOne({"KEY", "INDEX"}).empty())
      {
        Condition();
        ColumnName();
        Need("TO");
        ColumnName();
        return false;
      }
      TakeOne({"TO", "AS"});
      if (!Take('=') && !rename.empty()) Unexpected();
      const auto next = Qualified();
      plan.new_database = next.database;
      plan.new_table = next.table;
      rename = " RENAME TO " + Target(next);
      return true;
    }
    if (Take("ALTER"))
    {
      if (!TakeOne({"KEY", "INDEX"}).empty())
      {
        ColumnName();
        Take("NOT");
        Need("IGNORED");
        return false;
      }
      Take("COLUMN");
      const auto condition = Condition();
      const auto name = condition + Quote(ColumnName());
      if (Take("SET"))
      {
        Need("DEFAULT");
        const auto value = Default();
        out.push_back("ALTER COLUMN " + name + " SET DEFAULT " + value);
        return true;
      }
      Need("DROP");
      Need("DEFAULT");
      out.push_back("ALTER COLUMN " + name + " DROP DEFAULT");
      return true;
    }
    if (Take("CONVERT"))
    {
      if (Is("PARTITION") || Is("TABLE")) Unsupported("partition changes");
      Need("TO");
      if (!CharsetWord()) Unexpected();
      const auto charset = Charset();
      auto item = "CONVERT TO CHARACTER SET " + charset;
      auto collate = Take("COLLATE") ? Collation() : charset == "utf8mb4" ? source.utf8mb4_collation : std::string();
      plan.needs_utf8mb4_collation = collate.empty() && charset == "utf8mb4";
      if (!collate.empty()) item += " COLLATE " + Quote(collate);
      computed = true;
      out.push_back(item);
      return true;
    }
    if (Take("ALGORITHM") || Take("LOCK"))
    {
      Take('=');
      ++pos;
      return false;
    }
    if (Take("FORCE")) return false;
    if (!TakeOne({"ENABLE", "DISABLE"}).empty())
    {
      Need("KEYS");
      return false;
    }
    if (Is("ORDER"))
    {
      while (!Kind('e') && !Kind(';')) ++pos;
      return false;
    }
    for (const char *word : {"ANALYZE", "CHECK", "COALESCE", "EXCHANGE", "OPTIMIZE", "REBUILD", "REMOVE", "REORGANIZE",
                             "REPAIR", "TRUNCATE", "PARTITION"})
      if (Is(word)) Unsupported("partition changes");
    if (Is("DISCARD") || Is("IMPORT")) Unsupported("tablespace commands");
    std::string comment, charset, collate, options;
    bool found = false;
    while (TableOption(comment, charset, collate)) found = true;
    if (!found) Unexpected();
    if (charset == "utf8mb4" && collate.empty())
    {
      collate = source.utf8mb4_collation;
      plan.needs_utf8mb4_collation = collate.empty();
    }
    if (!charset.empty()) options += " DEFAULT CHARSET=" + charset;
    if (!collate.empty()) options += " COLLATE=" + Quote(collate);
    options += comment;
    if (!options.empty()) out.push_back(options.substr(1));
    return !options.empty();
  }
  void Alter()
  {
    const bool conditional = IfExists();
    const auto table = Table();
    plan.database = table.database;
    plan.table = table.table;
    plan.selected = Selected(table);
    if (!plan.selected)
    {
      CheckSkipped();
      return;
    }
    if (!refused.empty()) Unsupported(refused);
    if (Take("WAIT")) ++pos;
    else Take("NOWAIT");
    std::vector<std::string> items;
    std::string rename;
    do
    {
      if (Kind('e')) break;
      AlterClause(items, rename);
    } while (Take(',') || !Kind('e'));
    if (!plan.new_table.empty())
    {
      const TableKey next{plan.new_database, plan.new_table};
      if (!Selected(next)) Crosses();
      if (!SameName(next.database, table.database)) Unsupported("a cross-schema RENAME");
      if (next.table == table.table)
      {
        plan.new_database.clear();
        plan.new_table.clear();
        rename.clear();
      }
      else plan.renames.emplace_back(table, next);
    }
    const auto has = [&](const char *start) {
      return std::any_of(items.begin(), items.end(), [&](const std::string &item) { return item.rfind(start, 0) == 0; });
    };
    if (has("DROP PRIMARY KEY") && !has("ADD PRIMARY KEY")) Unsupported("the table is left without a PRIMARY KEY");
    for (const auto &item : items) plan.body += (plan.body.empty() ? " " : ", ") + item;
    const bool plain = items.size() == 1 && rename.empty() && !computed && !plan.session_default &&
                       (items[0].rfind("ADD COLUMN ", 0) == 0 || items[0].rfind("DROP COLUMN ", 0) == 0 ||
                        items[0].rfind("ALTER COLUMN ", 0) == 0 || items[0].rfind("COMMENT=", 0) == 0);
    if (!items.empty() && !plain) plan.body += ", ALGORITHM=COPY";
    plan.in_place = rename.empty() && !moved && !plan.session_default &&
                    std::all_of(items.begin(), items.end(), [](const std::string &item) {
                      for (const char *start : {"ADD COLUMN ", "DROP COLUMN ", "ALTER COLUMN ", "CONVERT TO ",
                                                "DEFAULT CHARSET=", "COLLATE=", "COMMENT"})
                        if (item.rfind(start, 0) == 0) return true;
                      return false;
                    });
    plan.sql = std::string("ALTER TABLE ") + (conditional ? "IF EXISTS " : "") + Target(table) + plan.body + (plan.body.empty() || rename.empty() ? "" : ",") + rename;
    plan.nothing = plan.body.empty() && rename.empty();
  }
  [[noreturn]] void Crosses() const { throw std::runtime_error("CDC RENAME crosses table selection boundary"); }
  void CheckSkipped()
  {
    for (; !Kind('e'); ++pos)
    {
      if (Is("EXCHANGE") && Is("PARTITION", 1)) Unsupported("EXCHANGE PARTITION of a table that is not transferred");
      if (Is("CONVERT") && Is("TABLE", 1)) Unsupported("CONVERT TABLE to a partition of a table that is not transferred");
      if (!Is("RENAME") || Is("COLUMN", 1) || Is("KEY", 1) || Is("INDEX", 1)) continue;
      ++pos;
      TakeOne({"TO", "AS"});
      Take('=');
      if (Kind('w') || Kind('`'))
      {
        const auto next = Qualified();
        if (Selected(next)) Crosses();
        plan.excluded_renames.push_back({{plan.database, plan.table}, next});
        --pos;
      }
      --pos;
    }
  }

  void Drop()
  {
    plan.if_exists = IfExists();
    std::string sql;
    do
    {
      const auto table = Table();
      if (!Selected(table))
      {
        plan.excluded_dropped.push_back(table);
        continue;
      }
      plan.dropped.push_back(table);
      sql += (sql.empty() ? "" : ", ") + Target(table);
    } while (Take(','));
    TakeOne({"RESTRICT", "CASCADE"});
    plan.selected = !plan.dropped.empty();
    const auto &first = plan.selected ? plan.dropped.front() : current;
    plan.database = first.database;
    plan.table = first.table;
    plan.sql = "DROP TABLE " + std::string(plan.if_exists ? "IF EXISTS " : "") + sql;
  }
  void Skip()
  {
    while (!Kind('e') && !Kind(';')) ++pos;
  }
  void Sequence()
  {
    IfExists();
    const auto table = Table();
    plan.database = table.database;
    plan.table = table.table;
    if (Selected(table)) Unsupported("sequences");
    Skip();
    plan.selected = false;
    plan.nothing = true;
  }
  void Database()
  {
    const bool drop = plan.operation == "DROP";
    IfExists();
    const auto name = Name();
    plan.operation = drop ? "DROP DATABASE" : "CREATE DATABASE";
    plan.database = name;
    plan.selected = !SystemDatabase(name) && (selection ? selection->Holds(name) : SameName(name, *allowed));
    if (plan.selected)
    {
      ValidName(name);
      if (plan.replace) Unsupported("CREATE OR REPLACE DATABASE " + name);
      if (!drop) plan.sql = "CREATE DATABASE IF NOT EXISTS " + Quote(name);
    }
    else plan.nothing = true;
    Skip();
  }
  void Rename()
  {
    IfExists();
    std::vector<std::pair<TableKey, TableKey>> all;
    do
    {
      const auto from = Table();
      if (Take("WAIT")) ++pos;
      else Take("NOWAIT");
      Need("TO");
      all.emplace_back(from, Qualified());
    } while (Take(','));
    size_t selected = 0;
    std::string sql;
    for (const auto &pair : all)
    {
      current = pair.first;
      if (Selected(pair.first) != Selected(pair.second)) Crosses();
      if (!Selected(pair.first))
      {
        plan.excluded_renames.push_back(pair);
        continue;
      }
      if (!SameName(pair.first.database, pair.second.database)) Unsupported("a cross-schema RENAME");
      sql += (sql.empty() ? "" : ", ") + Target(pair.first) + " TO " + Target(pair.second);
      plan.renames.push_back(pair);
      ++selected;
    }
    plan.selected = selected != 0;
    const auto &first = plan.selected ? plan.renames.front() : all.front();
    plan.database = first.first.database;
    plan.table = first.first.table;
    plan.new_database = first.second.database;
    plan.new_table = first.second.table;
    plan.sql = "RENAME TABLE " + sql;
  }

public:
  Parser(const std::string &query, const std::string &def, const std::string *allowed,
         const TableSelection *selection, const DdlSource &source)
      : tokens(Lex(query, source)), context(def), allowed(allowed), selection(selection), source(source) {}
  DdlPlan Run()
  {
    constexpr uint64_t oracle = 512;
    if (Take("SET"))
    {
      Need("STATEMENT");
      for (size_t depth = 0; !Kind('e') && (depth || !Is("FOR")); ++pos)
      {
        if (Kind('(')) ++depth;
        if (Kind(')') && depth) --depth;
      }
      Need("FOR");
      refused = "SET STATEMENT around DDL";
    }
    if (Take("CREATE"))
    {
      plan.operation = "CREATE";
      if (Take("OR")) { Need("REPLACE"); plan.replace = true; }
      if (Is("TEMPORARY") && Is("SEQUENCE", 1)) ++pos;
      if (Take("SEQUENCE")) Sequence();
      else if (Take("DATABASE") || Take("SCHEMA")) Database();
      else
      {
        Need("TABLE");
        Create();
        plan.sql = std::string(plan.replace ? "CREATE OR REPLACE TABLE " : "CREATE TABLE ") +
                   (plan.if_exists ? "IF NOT EXISTS " : "") + Target({plan.database, plan.table}) + plan.body;
      }
    }
    else if (Take("DROP"))
    {
      plan.operation = "DROP";
      if (Is("TEMPORARY") && Is("SEQUENCE", 1)) ++pos;
      if (Take("SEQUENCE")) Sequence();
      else if (Take("DATABASE") || Take("SCHEMA")) Database();
      else
      {
        Need("TABLE");
        Drop();
      }
    }
    else if (Take("RENAME"))
    {
      plan.operation = "RENAME";
      if (TakeOne({"TABLE", "TABLES"}).empty()) Unexpected();
      Rename();
    }
    else if (Take("TRUNCATE"))
    {
      plan.operation = "TRUNCATE";
      Take("TABLE");
      const auto table = Table();
      if (Take("WAIT")) ++pos;
      else Take("NOWAIT");
      plan.database = table.database;
      plan.table = table.table;
      plan.selected = Selected(table);
      plan.sql = "TRUNCATE TABLE " + Target(table);
    }
    else if (Take("ALTER"))
    {
      plan.operation = "ALTER";
      Take("ONLINE");
      if (Take("IGNORE")) refused = "ALTER IGNORE, which removes rows without a record of them";
      if (Take("SEQUENCE")) Sequence();
      else
      {
        Need("TABLE");
        Alter();
      }
    }
    else Unexpected();
    Take(';');
    if (plan.selected && !refused.empty()) Unsupported(refused);
    if (plan.selected && std::any_of(tokens.begin(), tokens.end(), [](const Token &token) {
          return token.text.find('\0') != std::string::npos; }))
      Unsupported("a text value with a zero byte");
    if ((plan.selected || (plan.operation != "CREATE" && plan.operation != "ALTER")) && !Kind('e')) Unexpected();
    if (plan.selected && (source.sql_mode & oracle)) Unsupported("sql_mode=ORACLE");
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
                const std::string &allowed_database, const DdlSource &source)
{
  return Parser(query, default_database, &allowed_database, nullptr, source).Run();
}

DdlPlan PlanFilteredDdl(const std::string &query, const std::string &default_database,
                        const TableSelection &selection, const DdlSource &source)
{
  return Parser(query, default_database, nullptr, &selection, source).Run();
}
}
