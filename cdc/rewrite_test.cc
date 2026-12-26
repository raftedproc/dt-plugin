#include "big_transaction.h"
#include "events.h"

#include <cstdlib>
#include <fcntl.h>
#include <functional>
#include <stdexcept>
#include <string>
#include <unistd.h>
#include <vector>

using namespace myduck::cdc;

static void Need(bool ok, const std::string &what)
{
  if (!ok) throw std::runtime_error("DT rewrite test failed: " + what);
}

static void Reject(const std::string &what, const std::function<void()> &f)
{
  try { f(); } catch (const std::runtime_error &) { return; }
  throw std::runtime_error("DT rewrite test expected a rejection: " + what);
}

static void Set(std::string &bytes, size_t offset, uint64_t value, unsigned length)
{
  for (unsigned i= 0; i < length; ++i) bytes[offset + i]= (value >> (8 * i)) & 255;
}

static uint32_t Oracle(const std::string &bytes)
{
  uint32_t crc= 0xffffffff;
  for (unsigned char byte : bytes)
  {
    crc^= byte;
    for (unsigned i= 0; i < 8; ++i)
      crc= (crc >> 1) ^ ((crc & 1) ? 0xedb88320 : 0);
  }
  return ~crc;
}

static std::string Seal(std::string event)
{
  auto input= event.substr(0, event.size() - 4);
  if (static_cast<unsigned char>(event[4]) == 15) input[17]&= ~1;
  Set(event, event.size() - 4, Oracle(input), 4);
  return event;
}

static std::string Event(unsigned type, const std::string &body, bool crc= true)
{
  std::string event(19, 0);
  event[4]= type;
  Set(event, 5, 17, 4);
  Set(event, 13, 123456, 4);
  event+= body;
  if (crc) event.append(4, 0);
  Set(event, 9, event.size(), 4);
  return crc ? Seal(event) : event;
}

static std::string Format(unsigned alg= 1, const std::string &version= "11.4.5-MariaDB")
{
  std::string body(57 + 164, 0);
  Set(body, 0, 4, 2);
  body.replace(2, version.size(), version);
  body[56]= 19;
  body[57 + 1]= 13;
  body[57 + 18]= 8;
  for (unsigned type : {23, 24, 25, 30, 31, 32})
    body[57 + type - 1]= type < 30 ? 8 : 10;
  body+= char(alg);
  return Event(15, body);
}

static std::string Map(const std::string &table, const std::string &types, const std::string &metadata, char id= 1)
{
  std::string body(8, 0);
  body[0]= id;
  body+= char(1);
  body+= "d";
  body+= char(0);
  body+= char(table.size());
  body+= table + char(0) + char(types.size()) + types + char(metadata.size()) + metadata;
  body+= char((1 << types.size()) - 1);
  return Event(19, body);
}

static std::string Rows(unsigned type, unsigned columns, const std::vector<std::string> &images, bool last= true, char id= 1)
{
  std::string body(8, 0);
  body[0]= id;
  body[6]= last;
  body+= char(columns);
  const std::string all(1, char((1 << columns) - 1));
  body+= all;
  if (type == 24) body+= all;
  for (const auto &image : images) body+= image;
  return Event(type, body);
}

static std::string Image(const std::string &values, char nulls= 0) { return nulls + values; }
static std::string Int(int value) { std::string out(4, 0); Set(out, 0, uint32_t(value), 4); return out; }
static std::string Text(const std::string &value) { return char(value.size()) + value; }
static std::string Long(const std::string &value) { std::string out(2, 0); Set(out, 0, value.size(), 2); return out + value; }

static std::string Twice(std::string_view text)
{
  std::string out;
  for (char c : text) { out+= c; if (c == 'e') out+= '!'; }
  return out;
}

static void Texts()
{
  const std::string format= Format();
  TableRewrite rewrite;
  rewrite.columns= 3;
  ColumnRewrite column;
  column.type= 15;
  column.metadata= std::string("\x90\x01", 2);
  column.length_bytes= 2;
  column.longest= 400;
  column.convert= Twice;
  rewrite.changed[1]= column;
  const auto find= [&](const TableKey &table) { return table.table == "t" ? &rewrite : nullptr; };
  const std::string types("\x03\x0f\x03", 3), old(std::string("\x64\0", 2)), wide= column.metadata;
  const auto same= [&](const std::string &in, const std::string &out, const std::string &what) {
    Need(RewriteRows(in, format, find) == out, what);
  };
  same(Map("t", types, old) + Rows(23, 3, {Image(Int(1) + Text("tee") + Int(7)), Image(Int(2) + Int(8), 2)}),
       Map("t", types, wide) + Rows(23, 3, {Image(Int(1) + Long("te!e!") + Int(7)), Image(Int(2) + Int(8), 2)}), "inserted text");
  same(Map("t", types, old) + Rows(24, 3, {Image(Int(1) + Text("e") + Int(7)), Image(Int(1) + Text("x") + Int(7))}),
       Map("t", types, wide) + Rows(24, 3, {Image(Int(1) + Long("e!") + Int(7)), Image(Int(1) + Long("x") + Int(7))}), "updated text");
  same(Map("u", types, old) + Rows(25, 3, {Image(Int(1) + Text("e") + Int(7))}),
       Map("u", types, old) + Rows(25, 3, {Image(Int(1) + Text("e") + Int(7))}), "another table");
  same(Map("u", types, old, 2) + Map("t", types, old) + Rows(25, 3, {Image(Int(1) + Text("e") + Int(7))}, false, 2) +
           Rows(23, 3, {Image(Int(1) + Text("e") + Int(7))}),
       Map("u", types, old, 2) + Map("t", types, wide) + Rows(25, 3, {Image(Int(1) + Text("e") + Int(7))}, false, 2) +
           Rows(23, 3, {Image(Int(1) + Long("e!") + Int(7))}), "two tables in one statement");
  same(Map("t", types + '\x08', old) + Rows(23, 4, {Image(Int(1) + Text("e") + Int(7) + std::string(8, 'h'))}),
       Map("t", types + '\x08', wide) + Rows(23, 4, {Image(Int(1) + Long("e!") + Int(7) + std::string(8, 'h'))}), "a hidden hash");
  Reject("another column count", [&] { RewriteRows(Map("t", types + types, old + old) + Rows(23, 6, {}), format, find); });
  std::vector<std::string> seen;
  rewrite.changed[1].check= [&](std::string_view text) { seen.emplace_back(text); if (text == "bad") throw std::runtime_error("bad text"); };
  rewrite.only_checks= true;
  const auto unchanged= [&](const std::string &in) { return RowsUnchanged(in, format, find); };
  const std::string update= Rows(24, 3, {Image(Int(1) + Long("e") + Int(7)), Image(Int(1) + Int(7), 2)});
  Need(unchanged(Map("t", types, wide) + update) && seen == std::vector<std::string>{"e"}, "texts are checked in place");
  Need(!unchanged(Map("t", types, old) + Rows(23, 3, {Image(Int(1) + Text("e") + Int(7))})), "another length in the log");
  Need(!unchanged(Map("t", types + '\x08', wide) + Rows(23, 4, {Image(Int(1) + Long("e") + Int(7) + std::string(8, 'h'))})), "a hidden hash is kept apart");
  Need(!unchanged(Map("t", types, wide)) && unchanged(Map("u", types, wide)), "a statement without rows");
  Need(!unchanged(Map("t", types, wide) + Rows(23, 3, {Image(Int(1) + Long(std::string(401, 'x')) + Int(7))})), "a text longer than the column");
  Reject("a checked text", [&] { unchanged(Map("t", types, wide) + Rows(25, 3, {Image(Int(1) + Long("bad") + Int(7))})); });
  rewrite.only_checks= false;
  Need(!unchanged(Map("t", types, wide) + update), "a converted table");
  rewrite.changed[1].longest= 2;
  Reject("a text that is too long", [&] { same(Map("t", types, old) + Rows(23, 3, {Image(Int(1) + Text("ee") + Int(7))}), "", ""); });
  rewrite.skip= true;
  same(Map("t", types, old) + Rows(23, 3, {Image(Int(1) + Text("e") + Int(7))}), "", "a skipped table");
  same(Map("t", types, old) + Map("u", types, old, 2) + Rows(25, 3, {Image(Int(1) + Text("e") + Int(7))}, false, 2) +
           Rows(23, 3, {Image(Int(1) + Text("e") + Int(7))}),
       Map("u", types, old, 2) + Rows(25, 3, {Image(Int(1) + Text("e") + Int(7))}, true, 2), "the end moves to the last kept event");
}

static void Versions()
{
  const std::string format= Format(), types("\x03\x03\x11\x11", 4), times("\x06\x06", 2);
  const std::string start(7, '\x01'), now= "\xff\xff\xff\xff\x0f\x42\x3f", old(7, '\x02');
  TableRewrite rewrite;
  rewrite.columns= 2;
  rewrite.hidden_period= true;
  const auto find= [&](const TableKey &) { return &rewrite; };
  const auto row= [&](int id, int value, const std::string &end) { return Image(Int(id) + Int(value) + start + end); };
  const auto plain= [&](int id, int value) { return Image(Int(id) + Int(value)); };
  const auto same= [&](const std::string &rows, const std::string &out, const std::string &what) {
    Need(RewriteRows(Map("t", types, times) + rows, format, find) ==
         (out.empty() ? out : Map("t", types.substr(0, 2), "") + out), what);
  };
  same(Rows(23, 4, {row(1, 1, now), row(2, 2, old)}), Rows(23, 2, {plain(1, 1)}), "history rows are left out");
  same(Rows(24, 4, {row(1, 1, now), row(1, 2, now)}, false) + Rows(23, 4, {row(1, 1, old)}),
       Rows(24, 2, {plain(1, 1), plain(1, 2)}), "an update");
  same(Rows(24, 4, {row(1, 1, now), row(1, 1, old), row(2, 2, now), row(2, 3, now), row(3, 3, now), row(3, 3, old)}),
       Rows(25, 2, {plain(1, 1)}, false) + Rows(24, 2, {plain(2, 2), plain(2, 3)}, false) + Rows(25, 2, {plain(3, 3)}), "ended rows");
  same(Rows(25, 4, {row(1, 1, old)}), "", "DELETE HISTORY");
  Reject("no period columns", [&] { RewriteRows(Map("t", types.substr(0, 2), "") + Rows(23, 2, {plain(1, 1)}), format, find); });
  rewrite.hidden_period= false;
  rewrite.columns= 4;
  rewrite.row_end= 3;
  Need(RewriteRows(Map("t", types, times) + Rows(24, 4, {row(1, 1, now), row(1, 1, old)}), format, find) ==
       Map("t", types, times) + Rows(25, 4, {row(1, 1, now)}), "period columns of the table");
}

static void Splitting()
{
  const std::string map= Map("t", "\x03", "");
  const auto row= [](int value, bool last) { return Rows(23, 1, {Image(Int(value))}, last); };
  const std::string statement= map + row(1, false) + row(2, false) + row(3, true);
  const auto split= [&](uint64_t limit) {
    std::vector<std::string> parts;
    StatementSplitter splitter(true, limit, [&](std::string part) { parts.push_back(std::move(part)); });
    for (const auto &event : Events(statement + map + row(4, true))) splitter.Add(event);
    return parts;
  };
  Need(split(1 << 20) == std::vector<std::string>{statement, map + row(4, true)}, "whole statements");
  Need(split(map.size() + 2 * row(1, true).size()) == std::vector<std::string>{map + row(1, false) + row(2, true), map + row(3, true),
                                                                              map + row(4, true)}, "two events in a part");
  Need(split(1).size() == 4, "one event in a part");
}

static std::string Query(const std::string &sql)
{
  std::string body(13, 0);
  body[8]= 1;
  return Event(2, body + "d" + char(0) + sql);
}

static void Files()
{
  char path[]= "/tmp/dt-rewrite-XXXXXX";
  Need(mkdtemp(path) != nullptr, "a folder");
  const int folder= open(path, O_RDONLY | O_DIRECTORY);
  const auto all= [&](const BigTransaction &file) {
    BigTransactionReader reader(folder, file);
    std::string out;
    for (std::string_view event; reader.Next(event);) out+= event;
    return out;
  };
  const std::string start= Format() + Event(162, std::string(19, 0)) + Query("BEGIN"), end= Event(16, std::string(8, 0));
  const std::string big= Rows(23, 1, {Image(std::string(3 << 20, 'x'))}), small= Rows(23, 1, {Image(Int(1))});
  BigTransactionWriter writer(folder, start);
  for (const auto &event : {small, Query("SAVEPOINT `a`"), big, small, Query("ROLLBACK TO `a`"), small, Query("SAVEPOINT `b`"), small,
                            Query("ROLLBACK TO `b`"), big, end}) writer.Add(event);
  const auto payload= writer.Finish("logs/source-bin.000007", 99);
  const auto file= FindBigTransaction(payload);
  Need(file && file->file == "transaction-source-bin.000007-99" && file->size == writer.Size(), "the reference");
  Need(all(*file) == start + small + small + big + end, "savepoints in the file");
  Need(!FindBigTransaction(start + small + end) && Events(payload).size() == 4, "ordinary transactions");
  RemoveBigTransactions(folder, {file->file}, "source-bin.000008", 4);
  RemoveBigTransactions(folder, {}, "logs/source-bin.000007", 98);
  RemoveBigTransactions(folder, {}, "source-bin.000006", 500);
  Need(BigTransactionBytes(folder) == file->size, "the size of the files");
  all(*file);
  Reject("a file of another length", [&] { all({file->file, file->size + 1}); });
  RemoveBigTransactions(folder, {}, "source-bin.000007", 99);
  Reject("a removed file", [&] { all(*file); });

  std::string identifier(12, 0);
  identifier+= char(0x4c);
  identifier+= std::string("\x07\0\0\0\x02\x01", 6) + "abc";
  auto xa= ReadXa(Event(162, identifier));
  Need(xa.phase == XaTransaction::Prepare && xa.file == "prepared-BwAAAAIBYWJj", "XA PREPARE: " + xa.file);
  const auto name= xa.file;
  identifier[12]= char(0x8d);
  xa= ReadXa(Event(162, identifier));
  Need(xa.phase == XaTransaction::Complete && xa.file == name, "XA COMMIT");
  Need(ReadXa(Event(162, std::string(19, 0))).phase == XaTransaction::None, "no XA");
  Need(QueryText(Query("XA COMMIT 'a'"), true) == "XA COMMIT 'a'" && QueryText(small, true).empty(), "query text");
  const auto commit= [&](uint64_t position) {
    return FindBigTransaction(PreparedTransaction(folder, Format(), Event(162, identifier), name, "source-bin.000009", position));
  };
  const auto prepare= [&](const std::string &rows) {
    BigTransactionWriter prepared(folder, Format());
    prepared.Add(rows);
    prepared.Prepare(name);
  };
  Reject("a transaction prepared before the start", [&] { commit(10); });
  prepare(small);
  const auto one= commit(10);
  Need(one && all(*one) == Format() + small, "a prepared transaction");
  const std::string other= Rows(23, 1, {Image(Int(2))});
  prepare(other);
  Need(all(*commit(10)) == Format() + small, "XA COMMIT read twice");
  prepare(other);
  const auto two= commit(20);
  Need(all(*two) == Format() + other && all(*one) == Format() + small, "the same identifier again");
  RemoveBigTransactions(folder, {}, "source-bin.000009", 10);
  all(*two);
  RemoveBigTransaction(folder, two->file);
  RemoveBigTransaction(folder, two->file);
  prepare(small);
  RemoveBigTransactions(folder, {}, "source-bin.000009", 10);
  all(*commit(30));
  prepare(small);
  RemoveBigTransactions(folder, {}, "source-bin.000009", 30, true);
  { BigTransactionWriter unfinished(folder, start); }
  close(folder);
  Need(rmdir(path) == 0, "nothing is left");
}

int main()
{
  Texts();
  Versions();
  Splitting();
  Files();
}
