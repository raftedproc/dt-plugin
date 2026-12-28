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

static void Splitting()
{
  const std::string map= Map("t", "\x03", "");
  const auto row= [](int value, bool last) { return Rows(23, 1, {Image(Int(value))}, last); };
  const std::string statement= map + row(1, false) + row(2, false) + row(3, true);
  const auto split= [&](uint64_t limit) {
    std::vector<std::string> parts;
    StatementSplitter splitter(true, limit, [&](std::string part, bool) { parts.push_back(std::move(part)); });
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
  RemoveBigTransactions(folder, {file->file});
  Need(BigTransactionBytes(folder) == file->size, "the size of the files");
  all(*file);
  Reject("a file of another length", [&] { all({file->file, file->size + 1}); });
  RemoveBigTransactions(folder, {});
  Reject("a removed file", [&] { all(*file); });
  const auto ambiguous= [&](const std::string &last) {
    BigTransactionWriter refused(folder, start);
    for (const auto &event : {Query("SAVEPOINT `a`"), small, Query("SAVEPOINT `a`"), small, Query("ROLLBACK TO `a`"), small, last})
      refused.Add(event);
    return refused.Finish("source-bin.000009", 4);
  };
  Reject("an ambiguous savepoint", [&] { ambiguous(end); });
  RemoveBigTransaction(folder, FindBigTransaction(ambiguous(Query("ROLLBACK")))->file);
  { BigTransactionWriter unfinished(folder, start); }
  close(folder);
  Need(rmdir(path) == 0, "nothing is left");
}

int main()
{
  Splitting();
  Files();
}
