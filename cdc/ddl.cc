#include "ddl.h"

#include <algorithm>
#include <initializer_list>
#include <map>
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
    if (c < 32 || c == 127) RejectName(s, "has a control character");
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
  bool glued = false;
};
constexpr uint64_t real_as_float = 1, ansi_quotes = 4, oracle = 512;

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
    else
      text += s[i];
  }
  ++i;
  return text;
}

std::vector<Token> Lex(const std::string &s, const DdlCollations &source)
{
  const auto check = [&](const std::string &text) {
    if (source.utf8_names || std::none_of(text.begin(), text.end(), High)) return;
    RejectName({}, "has letters outside ASCII, and the client that ran the statement did not use UTF-8; take a new snapshot");
  };
  if (s.empty() || s.size() > 1024 * 1024 || s.find('\0') != std::string::npos) Reject();
  const bool escapes = !(source.sql_mode & kNoBackslashEscapes);
  std::vector<Token> tokens;
  bool glued = false;
  for (size_t i = 0; i < s.size();)
  {
    const char c = s[i];
    if (c == ' ' || (c >= '\t' && c <= '\r')) { ++i; glued = false; continue; }
    if (const size_t next = SkipComment(s, i); next != i) { i = next; glued = false; continue; }
    if (static_cast<unsigned char>(c) < 32 || c == 127) Reject();
    const size_t start = i;
    Token token{c, {}, glued};
    const char following = i + 1 < s.size() ? s[i + 1] : ' ';
    if (c == '`' || (c == '"' && (source.sql_mode & ansi_quotes)))
    {
      token.kind = '`';
      token.text = TextValue(s, i, false);
      check(token.text);
    }
    else if (c == '\'' || c == '"')
    {
      token.kind = '\'';
      token.text = TextValue(s, i, escapes);
      check(token.text);
    }
    else if (following == '\'' && (c == 'x' || c == 'X' || c == 'b' || c == 'B'))
    {
      token.kind = 'l';
      ++i;
      const auto digits = TextValue(s, i, false);
      if (digits.find_first_not_of("0123456789abcdefABCDEF") != std::string::npos) Reject();
      token.text = std::string(1, c) + "'" + digits + "'";
    }
    else if (following == '\'' && (c == 'n' || c == 'N'))
    {
      token.kind = '\'';
      ++i;
      token.text = TextValue(s, i, escapes);
      check(token.text);
    }
    else if (Digit(c) || (c == '.' && Digit(following) && (tokens.empty() || !glued ||
                                                           (tokens.back().kind != 'w' && tokens.back().kind != '`'))))
    {
      token.kind = 'n';
      if (c == '0' && (following == 'x' || following == 'b')) i += 2;
      while (i < s.size() && (Word(s[i]) || s[i] == '.' ||
                              ((s[i] == '+' || s[i] == '-') && (s[i - 1] == 'e' || s[i - 1] == 'E') && Digit(s[start])))) ++i;
      token.text = s.substr(start, i - start);
      if (token.text.find_first_not_of("0123456789") != std::string::npos &&
          token.text.find_first_not_of("0123456789.eE+-") != std::string::npos &&
          !(token.text[0] == '0' && token.text.size() > 2 && (token.text[1] == 'x' || token.text[1] == 'b')))
        token.kind = 'w';
      check(token.text);
    }
    else if (Word(c))
    {
      while (i < s.size() && Word(s[i])) ++i;
      token.kind = 'w';
      token.text = s.substr(start, i - start);
      check(token.text);
    }
    else
    {
      token.text = std::string(1, c);
      ++i;
    }
    tokens.push_back(std::move(token));
    glued = true;
    if (tokens.size() > 32768) Reject();
  }
  tokens.push_back({'e', "", false});
  return tokens;
}

std::string Render(const Token &token)
{
  return token.kind == '`' ? Quote(token.text) : token.kind == '\'' ? Quote(token.text, '\'') : token.text;
}

class Parser
{
  std::vector<Token> tokens;
  size_t pos = 0;
  const std::string &context;
  const std::string *allowed;
  const TableSelection *selection;
  const bool folded;
  const DdlCollations &collations;
  DdlPlan plan;
  TableKey current;
  std::set<std::string> keyed;
  std::string increment;
  std::vector<std::string> extra_keys;
  bool increment_unique = false;
  bool charset_given = false;
  bool table_default = false;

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
    throw std::runtime_error("unsupported CDC DDL: " + what);
  }
  [[noreturn]] void Unexpected() const
  {
    if (tokens[pos].kind == 'e') Reject();
    Unsupported("not understood at " + (tokens[pos].kind == '\'' ? std::string("a text value") :
                                        Render(tokens[pos]).substr(0, 64)));
  }
  void Need(const char *word) { if (!Take(word)) Unexpected(); }
  void Need(char c) { if (!Take(c)) Unexpected(); }
  std::string Identifier()
  {
    if (tokens[pos].kind != 'w' && tokens[pos].kind != '`') Unexpected();
    std::string s = tokens[pos++].text;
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
  std::string Balanced()
  {
    if (tokens[pos].kind != '(') Unexpected();
    std::string out;
    size_t depth = 0;
    do
    {
      const auto &token = tokens[pos];
      if (token.kind == 'e' || token.kind == ';') Reject();
      if (token.kind == '(') ++depth;
      if (token.kind == ')') --depth;
      if (!out.empty() && !token.glued) out += ' ';
      out += Render(token);
      ++pos;
    } while (depth);
    return out;
  }
  bool SameName(const std::string &a, const std::string &b) const
  {
    return folded ? Upper(a) == Upper(b) : a == b;
  }
  TableKey Table()
  {
    std::string first = Identifier();
    if (Take('.'))
    {
      ValidDatabase(first);
      if (allowed && !SameName(first, *allowed)) Reject();
      return {std::move(first), Identifier()};
    }
    ValidDatabase(context);
    if (allowed && !SameName(context, *allowed)) Reject();
    return {context, std::move(first)};
  }
  TableKey OtherTable()
  {
    std::string first = Identifier();
    if (Take('.')) return {std::move(first), Identifier()};
    return {current.database, std::move(first)};
  }
  std::string Target(const TableKey &table) const { return Quote(table.database) + "." + Quote(table.table); }
  bool Selected(const TableKey &table) const { return !selection || selection->Matches(table); }

  struct TextOptions
  {
    std::string charset, collate;
    bool binary = false;
  };
  bool Charset(std::string &name)
  {
    if (!Take("CHARSET"))
    {
      if (!Is("CHARACTER") && !Is("CHAR")) return false;
      if (!Is("SET", 1)) return false;
      pos += 2;
    }
    Take('=');
    if (tokens[pos].kind != 'w' && tokens[pos].kind != '\'' && tokens[pos].kind != '`') Unexpected();
    name = tokens[pos++].text;
    for (char &c : name) if (c >= 'A' && c <= 'Z') c += 'a' - 'A';
    if (name == "utf8") name = "utf8mb3";
    if (name != "utf8mb4" && name != "utf8mb3" && name != "default")
      Unsupported("the character set " + name + ", the target stores only UTF-8 text");
    if (name == "default") name.clear();
    return true;
  }
  bool Collate(std::string &name)
  {
    if (!Take("COLLATE")) return false;
    Take('=');
    if (tokens[pos].kind == '\'') name = tokens[pos++].text;
    else name = Identifier();
    ValidName(name);
    if (Upper(name) == "DEFAULT") name.clear();
    return true;
  }
  const std::string &DefaultCollation(const std::string &charset) const
  {
    return charset == "utf8mb4" ? collations.utf8mb4 : collations.utf8mb3;
  }
  std::string TextSql(const TextOptions &options)
  {
    std::string out, collate = options.collate;
    if (!options.charset.empty())
    {
      out = " CHARACTER SET " + options.charset;
      if (collate.empty() && options.binary) collate = options.charset + "_bin";
      if (collate.empty()) collate = DefaultCollation(options.charset);
      charset_given |= collate.empty();
    }
    else if (options.binary && collate.empty()) out = " BINARY";
    if (!collate.empty()) out += " COLLATE " + Quote(collate);
    plan.text |= options.charset.empty() && collate.empty();
    return out;
  }

  struct TypeInfo
  {
    bool text = false, integer = false, serial = false;
    TextOptions options;
  };
  bool TextOption(TextOptions &options)
  {
    if (Charset(options.charset) || Collate(options.collate)) return true;
    if (Take("BINARY")) return options.binary = true;
    if (Take("ASCII")) Unsupported("the character set ascii");
    if (Take("UNICODE")) Unsupported("the character set ucs2");
    return false;
  }
  std::string Type(TypeInfo &info)
  {
    if (tokens[pos].kind != 'w') Unexpected();
    const bool ora = (collations.sql_mode & oracle) != 0;
    std::string type = Upper(tokens[pos++].text), out;
    const auto in = [&](std::initializer_list<const char *> names) {
      for (const char *name : names) if (type == name) return true;
      return false;
    };
    if (type == "NATIONAL" || type == "NCHAR" || type == "NVARCHAR")
    {
      info.options.charset = "utf8mb3";
      if (type == "NATIONAL") type = Take("VARCHAR") ? "VARCHAR" : (TakeOne({"CHAR", "CHARACTER"}).empty() ? "" : "CHAR");
      else if (type == "NVARCHAR") type = "VARCHAR";
      else type = Take("VARCHAR") ? "VARCHAR" : "CHAR";
      if (type.empty()) Unexpected();
    }
    if (type == "CHARACTER") type = "CHAR";
    if (type == "CHAR" && Take("VARYING")) type = "VARCHAR";
    if (type == "CHAR" && Take("BYTE")) type = "BINARY";
    if (type == "VARCHARACTER" || (ora && type == "VARCHAR2")) type = "VARCHAR";
    if (type == "LONG")
    {
      if (Take("VARBINARY")) type = "MEDIUMBLOB";
      else
      {
        TakeOne({"VARCHAR", "VARCHARACTER"});
        type = "MEDIUMTEXT";
      }
    }
    if (ora && type == "DATE") type = "DATETIME";
    if (ora && type == "RAW") type = "VARBINARY";
    if (ora && type == "CLOB") type = "LONGTEXT";
    if (ora && type == "BLOB" && !Kind('(')) type = "LONGBLOB";
    if (ora && type == "NUMBER") type = Kind('(') ? "DECIMAL" : "DOUBLE";
    if (type == "REAL") type = collations.sql_mode & real_as_float ? "FLOAT" : "DOUBLE";
    if (type == "DOUBLE" || type == "REAL") Take("PRECISION");
    if (type == "DEC" || type == "FIXED") type = "DECIMAL";
    if (type == "FLOAT4") type = "FLOAT";
    if (type == "FLOAT8") type = "DOUBLE";
    if (type == "INT1") type = "TINYINT";
    if (type == "INT2") type = "SMALLINT";
    if (type == "INT3" || type == "MIDDLEINT") type = "MEDIUMINT";
    if (type == "INT4") type = "INT";
    if (type == "INT8") type = "BIGINT";
    if (type == "SERIAL")
    {
      info.serial = info.integer = true;
      return "BIGINT UNSIGNED";
    }
    info.integer = in({"TINYINT", "SMALLINT", "MEDIUMINT", "INT", "INTEGER", "BIGINT"});
    const bool number = info.integer || in({"DECIMAL", "NUMERIC", "FLOAT", "DOUBLE"});
    const bool list = in({"ENUM", "SET"});
    info.text = list || in({"CHAR", "VARCHAR", "TINYTEXT", "TEXT", "MEDIUMTEXT", "LONGTEXT"});
    if (in({"GEOMETRY", "POINT", "LINESTRING", "POLYGON", "MULTIPOINT", "MULTILINESTRING", "MULTIPOLYGON",
            "GEOMETRYCOLLECTION", "VECTOR"}))
      Unsupported("the type " + type + ", which the DuckDB engine does not have");
    if (!number && !info.text && !in({"BINARY", "VARBINARY", "TINYBLOB", "BLOB", "MEDIUMBLOB", "LONGBLOB", "DATE", "YEAR",
                                      "TIME", "DATETIME", "TIMESTAMP", "BOOL", "BOOLEAN", "BIT", "JSON", "UUID", "INET4",
                                      "INET6"}))
      Unsupported("the type " + type);
    out = type;
    if (Take('('))
    {
      out += '(';
      for (bool first = true; first || Take(','); first = false)
      {
        if (!first) out += ',';
        if (list) out += Quote(Text(), '\'');
        else if (tokens[pos].kind == 'n' && tokens[pos].text.find_first_not_of("0123456789") == std::string::npos)
          out += tokens[pos++].text;
        else Unexpected();
      }
      Need(')');
      out += ')';
    }
    else if (list) Unexpected();
    if (number)
    {
      bool is_unsigned = false, zerofill = false;
      for (;;)
      {
        if (Take("UNSIGNED")) is_unsigned = true;
        else if (Take("ZEROFILL")) is_unsigned = zerofill = true;
        else if (!Take("SIGNED")) break;
      }
      if (is_unsigned) out += " UNSIGNED";
      if (zerofill) out += " ZEROFILL";
    }
    if (info.text) while (TextOption(info.options)) {}
    return out;
  }

  static bool Now(const std::string &word)
  {
    return word == "CURRENT_TIMESTAMP" || word == "NOW" || word == "LOCALTIME" || word == "LOCALTIMESTAMP" ||
           word == "CURDATE" || word == "CURRENT_DATE" || word == "CURTIME" || word == "CURRENT_TIME";
  }
  std::string Default(bool &known, bool &null)
  {
    known = true;
    null = false;
    const size_t start = pos;
    std::string out;
    if (Kind('(')) out = Balanced();
    else if (Kind('\'')) out = Quote(Text(), '\'');
    else if (Kind('l')) out = tokens[pos++].text;
    else if (Kind('n') || Kind('+') || Kind('-'))
    {
      if (Take('-')) out = "-";
      else Take('+');
      if (!Kind('n')) Unexpected();
      out += tokens[pos++].text;
    }
    else if (Kind('w'))
    {
      const std::string word = Upper(tokens[pos].text);
      if (word == "NEXT" || word == "NEXTVAL" || word == "PREVIOUS" || word == "LASTVAL")
      {
        known = false;
        if (word == "NEXT" || word == "PREVIOUS")
        {
          pos += 1;
          Need("VALUE");
          Need("FOR");
          OtherTable();
        }
        else
        {
          ++pos;
          Balanced();
        }
        return {};
      }
      out = word;
      ++pos;
      if (word == "NULL") null = true;
      else if (Kind('\''))
      {
        out = tokens[pos - 1].text;
        out += Quote(Text(), '\'');
      }
      else if (Kind('(')) out += Balanced();
      else if (word != "TRUE" && word != "FALSE" && !Now(word)) Unexpected();
    }
    else Unexpected();
    for (size_t i = start; i < pos; ++i)
      if (tokens[i].kind == '`') known = false;
      else if (tokens[i].kind == 'w')
      {
        const auto word = Upper(tokens[i].text);
        known &= Now(word) || word == "NULL" || word == "TRUE" || word == "FALSE" || word == "DATE" || word == "TIME" ||
                 word == "TIMESTAMP" || word[0] == '_';
      }
    return out;
  }

  struct Column
  {
    std::string name, sql;
  };
  void Reference(std::vector<std::string> columns, std::string name)
  {
    DdlForeignKey key;
    key.name = std::move(name);
    key.columns = std::move(columns);
    key.parent = OtherTable();
    if (Take('('))
    {
      do key.referenced.push_back(ColumnName()); while (Take(','));
      Need(')');
    }
    else key.referenced = key.columns;
    for (;;)
    {
      if (Take("MATCH")) { ++pos; continue; }
      if (!Is("ON") || (!Is("DELETE", 1) && !Is("UPDATE", 1))) break;
      ++pos;
      auto &action = Take("DELETE") ? key.on_delete : (Need("UPDATE"), key.on_update);
      if (Take("SET")) action = Take("NULL") ? "SET NULL" : (Need("DEFAULT"), "SET DEFAULT");
      else if (Take("NO")) { Need("ACTION"); action = "NO ACTION"; }
      else if (Take("CASCADE")) action = "CASCADE";
      else { Need("RESTRICT"); action = "RESTRICT"; }
    }
    plan.add_keys.push_back(std::move(key));
  }
  void Check()
  {
    Need("CHECK");
    Balanced();
  }
  Column Definition(bool existing_rows, const std::string &replaced = {})
  {
    Column out;
    out.name = ColumnName();
    TypeInfo info;
    const std::string type = Type(info);
    std::string attributes;
    bool null_seen = false, not_null = false, default_seen = false, generated = false, unique = false, primary = false;
    bool increments = info.serial;
    if (info.serial)
    {
      not_null = null_seen = unique = true;
      attributes = " NOT NULL AUTO_INCREMENT";
    }
    for (;;)
    {
      if (info.text && TextOption(info.options)) continue;
      if (Is("NOT") && Is("NULL", 1))
      {
        pos += 2;
        null_seen = not_null = true;
        attributes += " NOT NULL";
      }
      else if (Take("NULL"))
      {
        null_seen = true;
        attributes += " NULL";
      }
      else if (Take("DEFAULT"))
      {
        bool known = true, null = false;
        const auto value = Default(known, null);
        if (added && !known)
          plan.needs_empty = "the DEFAULT of `" + out.name + "` is computed for each row, and the log does not have the values";
        default_seen = true;
        if (!value.empty()) attributes += " DEFAULT " + value;
      }
      else if (Is("ON") && Is("UPDATE", 1))
      {
        pos += 2;
        if (!Kind('w') || !Now(Upper(tokens[pos].text))) Unexpected();
        attributes += " ON UPDATE " + Upper(tokens[pos++].text);
        if (Kind('(')) attributes += Balanced();
      }
      else if (Take("AUTO_INCREMENT"))
      {
        increments = true;
        attributes += " AUTO_INCREMENT";
      }
      else if (Take("PRIMARY"))
      {
        Take("KEY");
        primary = true;
        attributes += " PRIMARY KEY";
      }
      else if (Take("KEY"))
      {
        primary = true;
        attributes += " PRIMARY KEY";
      }
      else if (Take("UNIQUE"))
      {
        Take("KEY");
        unique = true;
      }
      else if (Take("COMMENT")) attributes += " COMMENT " + Quote(Text(), '\'');
      else if (Take("INVISIBLE")) {}
      else if (Is("GENERATED") || Is("AS"))
      {
        if (Take("GENERATED")) { Need("ALWAYS"); }
        Need("AS");
        if (Is("ROW")) Unsupported("system versioning");
        generated = true;
        attributes += " GENERATED ALWAYS AS " + Balanced();
        if (!TakeOne({"STORED", "PERSISTENT"}).empty()) attributes += " STORED";
        else
        {
          Take("VIRTUAL");
          attributes += " VIRTUAL";
        }
      }
      else if (Is("CHECK")) Check();
      else if (Is("CONSTRAINT"))
      {
        ++pos;
        if (!Is("CHECK")) ColumnName();
        Check();
      }
      else if (Take("REFERENCES")) Reference({out.name}, {});
      else if (Take("COMPRESSED"))
      {
        if (Take('=')) ++pos;
      }
      else if (Is("WITH") || Is("WITHOUT"))
      {
        if (!Is("SYSTEM", 1)) Unexpected();
        pos += 2;
        Need("VERSIONING");
      }
      else if (Take("COLUMN_FORMAT") || Take("STORAGE")) ++pos;
      else if (Kind('w') && Kind('=', 1)) pos += 3;
      else break;
    }
    if (increments)
    {
      increment = out.name;
      increment_unique |= unique && !primary;
    }
    if (primary) keyed.insert(Upper(out.name));
    if (existing_rows && not_null && !default_seen && !generated && !increments) plan.converts = true;
    if (type == "TIMESTAMP" || type.compare(0, 10, "TIMESTAMP(") == 0)
    {
      if (!collations.explicit_timestamp && (!null_seen || not_null) && !generated)
      {
        if (!not_null) attributes = " NOT NULL" + attributes;
        const bool computed = !default_seen && attributes.find(" ON UPDATE ") == std::string::npos;
        plan.implicit_timestamp |= computed;
        if (computed)
          attributes += timestamps || (!collations.timestamps.empty() && Upper(collations.timestamps[0]) != Upper(replaced)) ? " DEFAULT '0000-00-00 00:00:00'" :
                        " DEFAULT CURRENT_TIMESTAMP" + Precision(type) + " ON UPDATE CURRENT_TIMESTAMP" + Precision(type);
      }
      timestamps = true;
    }
    out.sql = Quote(out.name) + " " + type + (info.text ? TextSql(info.options) : std::string()) + attributes;
    return out;
  }
  bool timestamps = false;
  static std::string Precision(const std::string &type)
  {
    const auto open = type.find('(');
    return open == std::string::npos ? std::string() : type.substr(open);
  }

  std::string KeyParts(std::vector<std::string> &names)
  {
    std::string out;
    if (!TakeOne({"USING", "TYPE"}).empty()) ++pos;
    Need('(');
    do
    {
      names.push_back(ColumnName());
      out += (names.size() > 1 ? ", " : "") + Quote(names.back());
      if (Take('('))
      {
        if (!Kind('n')) Unexpected();
        out += "(" + tokens[pos++].text + ")";
        Need(')');
      }
      TakeOne({"ASC", "DESC"});
    } while (Take(','));
    Need(')');
    for (;;)
    {
      if (Take("COMMENT")) { Take('='); Text(); }
      else if (Take("NOT")) Need("IGNORED");
      else if (Take("IGNORED") || Take("VISIBLE") || Take("INVISIBLE")) {}
      else if (Take("WITH")) { Need("PARSER"); ++pos; }
      else if (!TakeOne({"USING", "TYPE"}).empty()) ++pos;
      else if (Kind('w') && !Is("PARTITION") && (Kind('=', 1) || Is("KEY_BLOCK_SIZE") || Is("CLUSTERING")))
      {
        ++pos;
        Take('=');
        ++pos;
      }
      else break;
    }
    return "(" + out + ")";
  }
  std::string TableKeySql()
  {
    std::string name;
    if (Take("CONSTRAINT") && !Is("PRIMARY") && !Is("UNIQUE") && !Is("FOREIGN") && !Is("CHECK")) name = ColumnName();
    std::vector<std::string> names;
    if (Take("PRIMARY"))
    {
      Need("KEY");
      if (!Kind('(') && !Is("USING") && !Is("TYPE")) ColumnName();
      const auto parts = KeyParts(names);
      for (const auto &key : names) keyed.insert(Upper(key));
      return "PRIMARY KEY " + parts;
    }
      exists |= IfExists();
    if (Take("FOREIGN"))
    {
      if (Unused(exists, kPrimaryKey, false)) return {};
      Need("KEY");
      IfExists();
      if (!Kind('(')) { auto own = ColumnName(); if (name.empty()) name = std::move(own); }
      Need('(');
      do names.push_back(ColumnName()); while (Take(','));
      Need(')');
      Need("REFERENCES");
      Reference(std::move(names), std::move(name));
      return {};
    }
    if (Is("CHECK"))
    {
      Check();
      return {};
    }
    const bool plain = Is("KEY") || Is("INDEX");
    const bool unique = Is("UNIQUE");
    if (TakeOne({"KEY", "INDEX", "UNIQUE", "FULLTEXT", "SPATIAL", "VECTOR"}).empty()) Unexpected();
    if (!plain) TakeOne({"KEY", "INDEX"});
    IfExists();
    std::string key;
    if (!Kind('(') && !Is("USING") && !Is("TYPE")) key = ColumnName();
    const auto parts = KeyParts(names);
    if (unique) extra_keys.push_back(Upper(names.front()));
    if (!plain) return {};
    keyed.insert(Upper(names.front()));
    return "KEY " + (key.empty() ? "" : Quote(key) + " ") + parts;
  }
  bool IfExists()
  {
    if (!Is("IF")) return false;
    ++pos;
    Take("NOT");
    Need("EXISTS");
    return true;
  }

  struct Options
  {
    TextOptions text;
    std::string comment;
    bool charset = false, collate = false, engine = false;
  };
  bool TableOption(Options &options)
  {
    if (Is("DEFAULT") && (Is("CHARSET", 1) || Is("CHARACTER", 1) || Is("CHAR", 1) || Is("COLLATE", 1))) ++pos;
    if (Charset(options.text.charset)) return options.charset = true;
    if (Collate(options.text.collate)) return options.collate = true;
    if (Take("ENGINE") || (Is("TYPE") && Kind('=', 1) && Take("TYPE")))
    {
      Take('=');
      if (!Kind('w') && !Kind('\'') && !Kind('`')) Unexpected();
      const auto engine = Upper(tokens[pos++].text);
      bool ordinary = false;
      for (const char *name : {"INNODB", "MYISAM", "ARIA", "MEMORY", "HEAP", "DUCKDB", "ROCKSDB", "TOKUDB"}) ordinary |= engine == name;
      if (!ordinary) Unsupported("the storage engine " + engine);
      return options.engine = true;
    }
    if (Take("COMMENT"))
    {
      Take('=');
      options.comment = " COMMENT=" + Quote(Text(), '\'');
      return true;
    }
    if (Is("WITH") && Is("SYSTEM", 1)) Unsupported("system versioning");
    if (Is("UNION")) Unsupported("UNION tables");
    if (Is("DATA") || Is("INDEX"))
    {
      if (!Is("DIRECTORY", 1)) return false;
      pos += 2;
      Take('=');
      Text();
      return true;
    }
    for (const char *name : {"AUTO_INCREMENT", "ROW_FORMAT", "KEY_BLOCK_SIZE", "MAX_ROWS", "MIN_ROWS", "AVG_ROW_LENGTH",
                             "PACK_KEYS", "STATS_AUTO_RECALC", "STATS_PERSISTENT", "STATS_SAMPLE_PAGES", "CHECKSUM",
                             "TABLE_CHECKSUM", "PAGE_CHECKSUM", "DELAY_KEY_WRITE", "TRANSACTIONAL", "INSERT_METHOD",
                             "PASSWORD", "TABLESPACE", "ENCRYPTED", "ENCRYPTION_KEY_ID"})
      if (Is(name))
      {
        ++pos;
        Take('=');
        if (Kind('e') || Kind(',')) Unexpected();
        ++pos;
        return true;
      }
    if ((Kind('w') || Kind('`')) && Kind('=', 1))
    {
      pos += 3;
      return true;
    }
    return false;
  }
  void Partitions()
  {
    if (!Is("PARTITION")) return;
    size_t depth = 0;
    for (; !Kind('e'); ++pos)
    {
      if (Kind(';')) Reject();
      if (Kind('(')) ++depth;
      if (Kind(')') && !depth--) Unexpected();
      if (!depth && (Is("SELECT") || Is("AS"))) Unsupported("CREATE TABLE ... SELECT");
    }
    if (depth) Reject();
  }
  std::string CreateBody()
  {
    std::string out = " (";
    Need('(');
    size_t count = 0;
    bool columns = false;
    do
    {
      if (Is("LIKE")) Unsupported("CREATE TABLE (LIKE ...)");
      if (Is("PERIOD")) Unsupported("PERIOD");
      std::string item;
      const bool key = Is("PRIMARY") || Is("KEY") || Is("INDEX") || Is("UNIQUE") || Is("FULLTEXT") || Is("SPATIAL") ||
                       Is("CONSTRAINT") || Is("FOREIGN") || Is("CHECK") || (Is("VECTOR") && (Is("KEY", 1) || Is("INDEX", 1)));
      if (key) item = TableKeySql();
      else
      {
        item = Definition(false).sql;
        columns = true;
      }
      if (item.empty()) continue;
      if (count++) out += ", ";
      out += item;
    } while (Take(','));
    Need(')');
    if (!columns) Reject();
    if (!increment.empty() && !keyed.count(Upper(increment)))
    {
      if (!increment_unique && std::find(extra_keys.begin(), extra_keys.end(), Upper(increment)) == extra_keys.end()) Reject();
      out += ", KEY " + Quote(increment) + " (" + Quote(increment) + ")";
    }
    Options options;
    while (!Kind('e') && !Is("PARTITION"))
    {
      Take(',');
      if (!TableOption(options)) Unexpected();
    }
    Partitions();
    out += ") ENGINE=DuckDB";
    if (options.charset && !options.text.charset.empty()) out += " DEFAULT CHARSET=" + options.text.charset;
    const auto &wanted = options.charset && !options.text.charset.empty() ? DefaultCollation(options.text.charset) :
                                                                            collations.table;
    const auto &collate = options.text.collate.empty() ? wanted : options.text.collate;
    if (!collate.empty()) out += " COLLATE=" + Quote(collate);
    else if (options.charset && !options.text.charset.empty()) charset_given = true;
    table_default = (!options.charset || options.text.charset.empty()) && options.text.collate.empty();
    return out + options.comment;
  }

  std::string Added()
  {
    increment.clear();
    plan.adds = true;
    auto column = Definition(true, true);
    if (!increment.empty())
      plan.needs_empty = "AUTO_INCREMENT column `" + column.name + "` numbers the rows that exist, and the log does not have the numbers";
    return column.sql;
  }
  std::string Place()
  {
    if (Take("FIRST")) return " FIRST";
    if (Take("AFTER")) return " AFTER " + Quote(ColumnName());
    return {};
  }
  void DropIndexName()
  {
    IfExists();
    plan.dropped_indexes.push_back(ColumnName());
  }
  void SkipRest()
  {
    size_t depth = 0;
    for (; !Kind('e') && (depth || !Kind(',')); ++pos)
    {
      if (Kind(';')) Reject();
      if (Kind('(')) ++depth;
      if (Kind(')') && !depth--) Unexpected();
    }
  }
  std::string AlterClause()
  {
    if (Take("ADD"))
    {
      if (Is("PRIMARY") || Is("KEY") || Is("INDEX") || Is("UNIQUE") || Is("FULLTEXT") || Is("SPATIAL") ||
          Is("CONSTRAINT") || Is("FOREIGN") || Is("CHECK") || (Is("VECTOR") && (Is("KEY", 1) || Is("INDEX", 1))))
      {
        auto key = TableKeySql();
        if (key.compare(0, 7, "PRIMARY") == 0)
        {
          plan.converts = true;
          return "ADD " + key;
        }
        return {};
      }
      if (Is("PARTITION")) { SkipRest(); return {}; }
      if (Is("SYSTEM") && Is("VERSIONING", 1)) Unsupported("system versioning");
      if (Is("PERIOD")) Unsupported("PERIOD");
      Take("COLUMN");
      const std::string exists = Is("IF") ? (IfExists(), "IF NOT EXISTS ") : "";
      if (Take('('))
      {
        std::string out;
        do out += (out.empty() ? "" : ", ") + ("ADD COLUMN " + exists + Added()); while (Take(','));
        Need(')');
        return out;
      }
      auto column = Added();
      return "ADD COLUMN " + exists + column + Place();
    }
    if (Take("DROP"))
    {
      if (Take("PRIMARY"))
      {
        Need("KEY");
        plan.converts = true;
        return "DROP PRIMARY KEY";
      }
      if (Is("KEY") || Is("INDEX")) { ++pos; DropIndexName(); return {}; }
      if (Take("FOREIGN"))
      {
        Need("KEY");
        IfExists();
        plan.drop_keys.push_back(ColumnName());
        return {};
      }
      if (Take("CONSTRAINT"))
      {
        IfExists();
        const auto name = ColumnName();
        plan.drop_keys.push_back(name);
        plan.dropped_indexes.push_back(name);
        return {};
      }
      if (Is("PARTITION"))
      {
        plan.needs_empty = "DROP PARTITION removes rows, and the log does not say which";
        SkipRest();
        return {};
      }
      if (Is("SYSTEM") && Is("VERSIONING", 1)) Unsupported("system versioning");
      Take("COLUMN");
      const std::string exists = Is("IF") ? (IfExists(), "IF EXISTS ") : "";
      const auto name = ColumnName();
      TakeOne({"RESTRICT", "CASCADE"});
      return "DROP COLUMN " + exists + Quote(name);
    }
    if (Take("MODIFY"))
    {
      Take("COLUMN");
      const std::string exists = Is("IF") ? (IfExists(), "IF EXISTS ") : "";
      const auto name = tokens[pos].text;
      auto column = Definition(true, name);
      plan.changed.push_back({column.name, column.name});
      return "MODIFY COLUMN " + exists + column.sql + Place();
    }
    if (Take("CHANGE"))
    {
      Take("COLUMN");
      const std::string exists = Is("IF") ? (IfExists(), "IF EXISTS ") : "";
      const auto name = ColumnName();
      auto column = Definition(true, name);
      plan.changed.push_back({name, column.name});
      return "CHANGE COLUMN " + exists + Quote(name) + " " + column.sql + Place();
    }
    if (Take("RENAME"))
    {
      if (Take("COLUMN"))
      {
        const std::string exists = Is("IF") ? (IfExists(), "IF EXISTS ") : "";
        const auto name = ColumnName();
        Need("TO");
        plan.changed.push_back({name, ColumnName()});
        return "RENAME COLUMN " + exists + Quote(name) + " TO " + Quote(plan.changed.back().second);
      }
      if (Is("KEY") || Is("INDEX"))
      {
        ++pos;
        DropIndexName();
        Need("TO");
        ColumnName();
        return {};
      }
      if (!Take('=')) TakeOne({"TO", "AS"});
      const auto to = Table();
      plan.new_database = to.database;
      plan.new_table = to.table;
      return {};
    }
    if (Take("ALTER"))
    {
      if (Is("KEY") || Is("INDEX")) { SkipRest(); return {}; }
      Take("COLUMN");
      const std::string exists = Is("IF") ? (IfExists(), "IF EXISTS ") : "";
      const auto name = ColumnName();
      if (Take("DROP"))
      {
        Need("DEFAULT");
        return "ALTER COLUMN " + exists + Quote(name) + " DROP DEFAULT";
      }
      Need("SET");
      Need("DEFAULT");
      bool known = true, null = false;
      const auto value = Default(known, null);
      if (value.empty()) return "ALTER COLUMN " + exists + Quote(name) + " DROP DEFAULT";
      return "ALTER COLUMN " + exists + Quote(name) + " SET DEFAULT " + value;
    }
    if (Is("CONVERT") && (Is("TABLE", 1) || Is("PARTITION", 1)))
      Unsupported("CONVERT of a table and a partition moves rows that are not in the log");
    if (Take("CONVERT"))
    {
      Need("TO");
      TextOptions options;
      if (!Charset(options.charset)) Unexpected();
      Collate(options.collate);
      if (options.charset.empty()) Unsupported("CONVERT TO CHARACTER SET DEFAULT");
      const auto collate = options.collate.empty() ? DefaultCollation(options.charset) : options.collate;
      charset_given |= collate.empty();
      plan.converts = true;
      return "CONVERT TO CHARACTER SET " + options.charset + (collate.empty() ? "" : " COLLATE " + Quote(collate));
    }
    if (Is("ENABLE") || Is("DISABLE")) { ++pos; Need("KEYS"); return {}; }
    if (Take("FORCE")) return {};
    if (Is("ALGORITHM") || Is("LOCK")) { ++pos; Take('='); ++pos; return {}; }
    if (Is("ORDER") && Is("BY", 1)) { pos = tokens.size() - 1; return {}; }
    if (Is("PARTITION") || (Is("REMOVE") && Is("PARTITIONING", 1)))
      options.collate = Named(options.collate, options.charset, {});
    {
      if (Is("REMOVE")) pos += 2;
      else Partitions();
      return {};
    }
    if (Is("TRUNCATE") && Is("PARTITION", 1))
    {
      plan.needs_empty = "TRUNCATE PARTITION removes rows, and the log does not say which";
      pos = tokens.size() - 1;
      return {};
    }
    if (Is("EXCHANGE") && !Selected(current))
    {
      ++pos;
      Need("PARTITION");
      ++pos;
      Need("WITH");
      Need("TABLE");
      if (Selected(OtherTable())) Unsupported("EXCHANGE PARTITION replaces rows that are not in the log");
      SkipRest();
      return {};
    }
    if (Is("EXCHANGE") || Is("IMPORT") || Is("DISCARD"))
      Unsupported(Upper(tokens[pos].text) + " brings in or removes rows that are not in the log");
    if (Is("COALESCE") || Is("REORGANIZE") || Is("REBUILD") || Is("OPTIMIZE") || Is("ANALYZE") || Is("CHECK"))
    {
      if (!Is("PARTITION", 1)) Unexpected();
      pos = tokens.size() - 1;
      return {};
    }
    Options options;
    std::string out;
    if (!TableOption(options)) Unexpected();
    while (TableOption(options)) {}
    if (options.charset && !options.text.charset.empty())
    {
      const auto collate = options.text.collate.empty() ? DefaultCollation(options.text.charset) : options.text.collate;
      charset_given |= collate.empty();
      out = "DEFAULT CHARACTER SET " + options.text.charset + (collate.empty() ? "" : " COLLATE " + Quote(collate));
    }
    else if (options.collate && !options.text.collate.empty()) out = "COLLATE " + Quote(options.text.collate);
    if (!options.comment.empty()) out += (out.empty() ? "" : ",") + options.comment;
    if (!out.empty() && out[0] == ' ') out.erase(0, 1);
    return out;
  }
  std::string AlterBody()
  {
    if (!TakeOne({"WAIT"}).empty()) ++pos;
    else Take("NOWAIT");
    std::string out;
    do
    {
      if (Kind('e')) break;
      const auto clause = AlterClause();
      if (!clause.empty()) out += (out.empty() ? " " : ", ") + clause;
      if (Is("PARTITION") || Is("REMOVE")) AlterClause();
    } while (Take(','));
    return out;
  }
  bool BoundaryCrossed() const
  {
    size_t depth = 0;
    for (size_t i = pos; i + 1 < tokens.size(); ++i)
    {
      if (tokens[i].kind == '(') ++depth;
      if (tokens[i].kind == ')' && depth) --depth;
      if (depth || tokens[i].kind != 'w') continue;
      const auto word = Upper(tokens[i].text);
      const auto after = Upper(tokens[i + 1].text);
      if (word != "RENAME" && word != "EXCHANGE" && !(word == "CONVERT" && (after == "TABLE" || after == "PARTITION"))) continue;
      if (i != pos && tokens[i - 1].kind != ',') continue;
      if (word != "RENAME") return true;
      const auto next = Upper(tokens[i + 1].text);
      if (tokens[i + 1].kind == 'w' && (next == "COLUMN" || next == "INDEX" || next == "KEY")) continue;
      return true;
    }
    return false;
  }

  bool SameSchema(const TableKey &a, const TableKey &b) const
  {
    return SameName(a.database, b.database);
  }
  std::pair<std::string, std::string> Name(const TableKey &table) const
  {
    if (folded) return {Upper(table.database), Upper(table.table)};
    return {table.database, table.table};
  }
  std::string RenameSql(const std::vector<std::pair<TableKey, TableKey>> &renames) const
  {
    std::string out = "RENAME TABLE ";
    for (size_t i = 0; i < renames.size(); ++i)
      out += (i ? ", " : "") + Target(renames[i].first) + " TO " + Target(renames[i].second);
    return out;
  }
  void RenameList(DdlPlan &plan, TableKey from, TableKey to)
  {
    struct Move
    {
      TableKey from, to;
      size_t chain;
    };
    struct Chain
    {
      TableKey first, last;
      bool selected = true;
    };
    constexpr size_t vacant = static_cast<size_t>(-1);
    std::vector<Move> moves;
    std::vector<Chain> chains;
    std::map<std::pair<std::string, std::string>, size_t> names;
    for (;;)
    {
      const auto source = names.emplace(Name(from), chains.size());
      if (source.second) chains.push_back({from, to});
      const size_t chain = source.first->second;
      if (chain == vacant) Reject();
      source.first->second = vacant;
      const auto destination = names.emplace(Name(to), chain);
      if (!destination.second)
      {
        if (destination.first == source.first || destination.first->second != vacant) Reject();
        destination.first->second = chain;
      }
      chains[chain].last = to;
      moves.push_back({std::move(from), std::move(to), chain});
      if (!Take(',')) break;
      from = Table();
      Need("TO");
      to = Table();
    }
    if (selection)
      for (auto &chain : chains)
      {
        chain.selected = selection->Matches(chain.first);
        if (chain.selected != selection->Matches(chain.last))
          throw std::runtime_error("CDC RENAME crosses table selection boundary");
      }
    std::vector<std::pair<TableKey, TableKey>> every;
    for (const auto &move : moves) every.emplace_back(move.from, move.to);
    std::vector<Move> kept;
    for (const auto &move : moves)
    {
      if (!chains[move.chain].selected) continue;
      if (selection && !SameSchema(move.from, move.to))
        throw std::runtime_error("unsupported CDC cross-schema RENAME");
      kept.push_back(move);
    }
    plan.selected = !kept.empty();
    if (!plan.selected) kept = std::move(moves);
    plan.database = kept[0].from.database;
    plan.table = kept[0].from.table;
    plan.new_database = kept[0].to.database;
    plan.new_table = kept[0].to.table;
    plan.renames = std::move(every);
    plan.journal = RenameSql(plan.renames);
    std::vector<std::pair<TableKey, TableKey>> applied;
    for (const auto &move : kept) applied.emplace_back(move.from, move.to);
    plan.sql = RenameSql(applied);
    if (!plan.selected || kept.size() == 1) return;
    std::map<std::pair<std::string, std::string>, size_t> index;
    const auto slot = [&](const TableKey &table) {
      const auto entry = index.emplace(Name(table), plan.swap_tables.size());
      if (entry.second) plan.swap_tables.push_back(table);
      return entry.first->second;
    };
    for (const auto &move : kept)
    {
      const size_t source = slot(move.from);
      plan.swap_moves.emplace_back(source, slot(move.to));
    }
  }
public:
  Parser(const std::string &query, const std::string &def, const std::string *allowed,
         const TableSelection *selection, bool folded, const DdlCollations &collations)
      : tokens(Lex(query, collations)), context(def), allowed(allowed), selection(selection), folded(folded),
        collations(collations) {}
  void DropList(const std::string &prefix)
  {
    std::string sql, journal;
    bool any = false;
    do
    {
      const auto table = Table();
      const bool selected = Selected(table);
      plan.dropped.push_back(table);
      journal += (journal.empty() ? "" : ", ") + Target(table);
      if (!selected) continue;
      sql += (sql.empty() ? "" : ", ") + Target(table);
      if (!any)
      {
        plan.database = table.database;
        plan.table = table.table;
      }
      any = true;
    } while (Take(','));
    TakeOne({"RESTRICT", "CASCADE"});
    if (!any)
    {
      plan.database = plan.dropped[0].database;
      plan.table = plan.dropped[0].table;
    }
    plan.selected = any;
    plan.journal = prefix + journal;
    plan.sql = any ? prefix + sql : plan.journal;
  }
  DdlPlan Run()
  {
    if (allowed) ValidDatabase(*allowed);
    std::string prefix, suffix;
    if (Take("CREATE"))
    {
      plan.operation = "CREATE";
      prefix = "CREATE TABLE ";
      if (Take("OR"))
      {
        Need("REPLACE");
        plan.replace = true;
        prefix = "CREATE OR REPLACE TABLE ";
      }
      Need("TABLE");
      if (plan.if_exists = IfExists()) prefix += "IF NOT EXISTS ";
      current = Table();
      if (!Selected(current)) return Excluded(prefix);
      if (Take("LIKE"))
      {
        plan.like = Table();
        suffix = " LIKE " + Target(plan.like);
      }
      else suffix = CreateBody();
    }
    else if (Take("DROP"))
    {
      plan.operation = "DROP";
      if (TakeOne({"TABLE", "TABLES"}).empty()) Unexpected();
      prefix = "DROP TABLE ";
      if (plan.if_exists = IfExists()) prefix += "IF EXISTS ";
      DropList(prefix);
      if (!Kind('e')) Unexpected();
      return std::move(plan);
    }
    else if (Take("RENAME"))
    {
      plan.operation = "RENAME";
      if (TakeOne({"TABLE", "TABLES"}).empty()) Unexpected();
      plan.if_exists = IfExists();
      auto from = Table();
      Need("TO");
      RenameList(plan, std::move(from), Table());
      if (!Kind('e')) Unexpected();
      return std::move(plan);
    }
    else if (Take("TRUNCATE"))
    {
      plan.operation = "TRUNCATE";
      Take("TABLE");
      current = Table();
      if (!TakeOne({"WAIT"}).empty()) ++pos;
      else Take("NOWAIT");
      prefix = "TRUNCATE TABLE ";
    }
    else if (Take("ALTER"))
    {
      plan.operation = "ALTER";
      Take("ONLINE");
      if (Take("IGNORE")) plan.needs_empty = "ALTER IGNORE can remove rows, and the log does not say which";
      Take("ONLINE");
      Need("TABLE");
      prefix = "ALTER TABLE ";
      if (plan.if_exists = IfExists()) prefix += "IF EXISTS ";
      current = Table();
      if (!Selected(current) && !BoundaryCrossed()) return Excluded(prefix);
      suffix = AlterBody();
    }
    else Reject();
    if (!Kind('e')) Unexpected();
    plan.database = current.database;
    plan.table = current.table;
    plan.selected = Selected(current);
    if (!plan.new_table.empty())
    {
      const TableKey to{plan.new_database, plan.new_table};
      if (plan.selected != Selected(to)) throw std::runtime_error("CDC RENAME crosses table selection boundary");
      if (selection && plan.selected && !SameSchema(current, to)) throw std::runtime_error("unsupported CDC cross-schema RENAME");
      if (suffix.empty())
      {
        DdlPlan renamed;
        renamed.operation = "RENAME";
        renamed.if_exists = plan.if_exists;
        renamed.dropped_indexes = std::move(plan.dropped_indexes);
        renamed.drop_keys = std::move(plan.drop_keys);
        renamed.add_keys = std::move(plan.add_keys);
        RenameList(renamed, current, to);
        return renamed;
      }
      plan.renames.emplace_back(current, to);
      plan.sql = plan.journal = prefix + Target(current) + suffix + ", RENAME TO " + Target(to);
    }
    else plan.sql = plan.journal = prefix + Target(current) + suffix;
    plan.nothing = plan.operation == "ALTER" && suffix.empty() && plan.needs_empty.empty();
    plan.body = std::move(suffix);
    plan.needs_utf8mb4 = charset_given;
    plan.needs_table = table_default;
    return std::move(plan);
  }
  DdlPlan Excluded(const std::string &prefix)
  {
    plan.selected = false;
    for (const auto &token : tokens) plan.references |= token.kind == 'w' && Upper(token.text) == "REFERENCES";
    plan.database = current.database;
    plan.table = current.table;
    plan.sql = plan.journal = prefix + Target(current);
    return std::move(plan);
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
                const std::string &allowed_database, bool folded, const DdlCollations &collations)
{
  return Parser(query, default_database, &allowed_database, nullptr, folded, collations).Run();
}

DdlPlan PlanFilteredDdl(const std::string &query, const std::string &default_database,
                        const TableSelection &selection, const DdlCollations &collations)
{
  return Parser(query, default_database, nullptr, &selection, selection.CaseMode() != 0, collations).Run();
}
}
