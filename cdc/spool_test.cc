#include "spool.h"

#include <algorithm>
#include <atomic>
#include <cstdlib>
#include <dirent.h>
#include <fcntl.h>
#include <fstream>
#include <iostream>
#include <stdexcept>
#include <sys/stat.h>
#include <thread>
#include <unistd.h>

using myduck::cdc::Spool;
using myduck::cdc::SpoolRecord;

namespace
{
constexpr uint64_t LIMIT = 512ULL << 20;

void Check(bool value)
{
  if (!value) throw std::runtime_error("test assertion failed");
}

template <class F> void Fails(F operation)
{
  bool failed = false;
  try { operation(); }
  catch (const std::runtime_error &) { failed = true; }
  Check(failed);
}

struct Temp
{
  std::string path;
  Temp()
  {
    char name[] = "/tmp/myduck-spool-test-XXXXXX";
    char *created = mkdtemp(name);
    Check(created != nullptr);
    path = created;
  }
  std::vector<std::string> Files() const
  {
    DIR *dir = opendir(path.c_str());
    Check(dir != nullptr);
    std::vector<std::string> files;
    while (auto *entry = readdir(dir))
      if (entry->d_name[0] != '.') files.push_back(path + "/" + entry->d_name);
    closedir(dir);
    std::sort(files.begin(), files.end());
    return files;
  }
  std::vector<std::string> Segments() const
  {
    auto files = Files();
    files.erase(std::remove_if(files.begin(), files.end(), [](const std::string &file) {
      return file.find("/spool-") == std::string::npos;
    }), files.end());
    return files;
  }
  ~Temp()
  {
    DIR *dir = opendir(path.c_str());
    if (!dir) return;
    while (auto *entry = readdir(dir))
      if (entry->d_name[0] != '.') unlink((path + "/" + entry->d_name).c_str());
    closedir(dir);
    rmdir(path.c_str());
  }
};

uint64_t Size(const std::string &path)
{
  struct stat st{};
  Check(stat(path.c_str(), &st) == 0);
  return st.st_size;
}

void Flip(const std::string &path, off_t offset)
{
  int fd = open(path.c_str(), O_RDWR | O_NOFOLLOW);
  Check(fd >= 0);
  char byte;
  Check(pread(fd, &byte, 1, offset) == 1);
  byte ^= 1;
  Check(pwrite(fd, &byte, 1, offset) == 1);
  Check(close(fd) == 0);
}

void Normal()
{
  Temp temp;
  uint64_t bytes;
  {
    Spool spool(temp.path, "source-A", 7, LIMIT);
    Check(spool.LastSequence() == 6 && spool.Last().sequence == 0);
    Check(spool.Append("bin.001", 12, std::string("a\0b", 3)) == 7);
    Check(spool.Append("bin.002", 44, "format+transaction") == 8);
    bytes = spool.Bytes();
    Check(bytes == 96 + 14 + 3 + 18);
    Check(spool.ReadAfter(0, 0).empty());
    auto one = spool.ReadAfter(0, 1);
    Check(one.size() == 1 && one[0].sequence == 7 && one[0].payload == std::string("a\0b", 3));
    Check(spool.ReadAfter(7, LIMIT).size() == 1);
    Check(spool.ReadAfter(8, LIMIT).empty());
    Check(spool.Last().source_position == 44 && spool.Last().source_file == "bin.002");
    Fails([&] { Spool collision(temp.path, "source-A", 1, LIMIT); });
    spool.DiscardThrough(8);
    Check(spool.Bytes() == bytes);
  }
  {
    Spool spool(temp.path, "source-A", 1, LIMIT);
    Check(spool.Bytes() == bytes && spool.LastSequence() == 8);
    Check(spool.Append("bin.002", 45, "next") == 9);
  }
  {
    Spool spool(temp.path, "source-A", 500, LIMIT);
    Check(spool.LastSequence() == 9);
  }
  Fails([&] { Spool wrong(temp.path, "source-B", 1, LIMIT); });
  for (const auto &file : temp.Files())
  {
    struct stat st{};
    Check(lstat(file.c_str(), &st) == 0 && S_ISREG(st.st_mode) && (st.st_mode & 0777) == 0600);
  }
}

void ReadBudgets()
{
  Temp temp;
  const std::string file = "bin.001", payload(900, 'x');
  const uint64_t first_size = myduck::cdc::SPOOL_RECORD_HEADER_BYTES + file.size() + payload.size();
  uint64_t total_size;
  {
    Spool spool(temp.path, "source", 1, LIMIT);
    bool full = true;
    Check(spool.ReadAfter(0, 1024, &full).empty() && !full);
    spool.Append(file, 10, payload);
    Check(spool.ReadAfter(0, 1024, &full).size() == 1 && !full);
    Check(spool.ReadAfter(0, first_size, &full).size() == 1 && full);
    Check(spool.ReadAfter(0, 1, &full).size() == 1 && full);
    spool.Append("archive/source-long-file.000002", 20, std::string(100, 'y'));
    total_size = spool.Bytes();
    auto batch = spool.ReadAfter(0, 1024, &full);
    Check(batch.size() == 1 && batch[0].payload.size() < 1024 && full);
    Check(spool.ReadAfter(0, total_size - 1, &full).size() == 1 && full);
    Check(spool.ReadAfter(0, total_size, &full).size() == 2 && full);
    Check(spool.ReadAfter(0, total_size + 1, &full).size() == 2 && !full);
    Check(spool.ReadAfter(1, 1024, &full).size() == 1 && !full);
    full = true;
    Check(spool.ReadAfter(2, 1024, &full).empty() && !full);
    full = true;
    Check(spool.ReadAfter(0, 0, &full).empty() && !full);
  }
  Spool reopened(temp.path, "source", 1, LIMIT);
  bool full = false;
  Check(reopened.ReadAfter(0, total_size - 1, &full).size() == 1 && full);
  Check(reopened.ReadAfter(0, total_size + 1, &full).size() == 2 && !full);
}

std::string Slurp(const std::string &path)
{
  std::ifstream in(path, std::ios::binary);
  return std::string((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
}

void Layouts()
{
  std::vector<SpoolRecord> records;
  for (int i = 0; i < 24; ++i)
    records.push_back({0, i % 5 ? "bin.001" : "archive/source-long-file.000002", uint64_t(100 + i),
                       std::string(i % 3 ? 900 : (3ULL << 20) + i * 7, char('a' + i))});
  Temp single, batch;
  {
    Spool one(single.path, "source", 1, LIMIT);
    for (const auto &record : records) one.Append(record.source_file, record.source_position, record.payload);
  }
  {
    Spool all(batch.path, "source", 1, LIMIT);
    Check(all.AppendBatch(records) == records.size());
  }
  auto a = single.Segments(), b = batch.Segments();
  Check(a.size() == b.size() && a.size() > 1);
  for (size_t i = 0; i < a.size(); ++i)
  {
    Check(a[i].substr(a[i].rfind('/')) == b[i].substr(b[i].rfind('/')));
    Check(Slurp(a[i]) == Slurp(b[i]));
  }
  for (const Temp *dir : {&single, &batch})
  {
    Spool spool(dir->path, "source", 1, LIMIT);
    auto whole = spool.ReadAfter(0, LIMIT);
    Check(whole.size() == records.size());
    for (size_t i = 0; i < whole.size(); ++i)
      Check(whole[i].sequence == i + 1 && whole[i].source_file == records[i].source_file &&
            whole[i].source_position == records[i].source_position && whole[i].payload == records[i].payload);
    uint64_t sequence = 0;
    for (size_t i = 0; i < records.size(); ++i)
    {
      auto one = spool.ReadAfter(sequence, 1);
      Check(one.size() == 1 && one[0].sequence == i + 1 && one[0].payload == records[i].payload);
      sequence = one[0].sequence;
    }
    auto tail = spool.ReadAfter(10, 5ULL << 20);
    Check(!tail.empty() && tail.front().sequence == 11);
  }
}

void IndexBytes()
{
  Temp temp;
  uint64_t after_two = 0;
  {
  Spool spool(temp.path, "source", 1, LIMIT);
  Check(spool.IndexBytes() == 0 && spool.Records() == 0);
  spool.Append("bin.001", 10, std::string(64, 'x'));
  const uint64_t one = spool.IndexBytes();
  Check(one > 0 && spool.Records() == 1);
  // The index is charged per record and does not follow the payload size.
  spool.Append("bin.001", 20, std::string(4096, 'x'));
  const uint64_t two = spool.IndexBytes();
  Check(two > one && spool.Records() == 2);
  // DiscardThrough drops index entries only together with a whole segment, so the entries of
  // the active segment stay until it rotates. That is why the status counter can stay above
  // zero while spool_bytes is already small.
  spool.DiscardThrough(1);
  Check(spool.Records() == 2 && spool.IndexBytes() == two);
  spool.DiscardThrough(2);
  Check(spool.Records() == 2 && spool.IndexBytes() == two);
  after_two = two;
  }
  // The figure is maintained incrementally, so it has to survive the restart path that rebuilds
  // the index from the segment files: a value that is only computed on append reads zero here.
  {
    Spool reopened(temp.path, "source", 3, LIMIT);
    Check(reopened.Records() == 2);
    Check(reopened.IndexBytes() == after_two);
  }
}

void PendingBytes()
{
  Temp temp;
  const std::string file = "bin.001", payload(900, 'x');
  Spool spool(temp.path, "source", 1, LIMIT);
  bool full = true;
  Check(spool.PendingBytes(0, 1024, &full) == 0 && !full);
  spool.Append(file, 10, payload);
  const uint64_t first_size = myduck::cdc::SPOOL_RECORD_HEADER_BYTES + file.size() + payload.size();
  Check(spool.PendingBytes(0, 1024, &full) == first_size && !full);
  Check(spool.PendingBytes(0, first_size, &full) == first_size && full);
  Check(spool.PendingBytes(0, 1, &full) == first_size && full);
  spool.Append("archive/source-long-file.000002", 20, std::string(100, 'y'));
  const uint64_t total_size = spool.Bytes();
  Check(spool.PendingBytes(0, 1024, &full) == first_size && full);
  Check(spool.PendingBytes(0, total_size - 1, &full) == first_size && full);
  Check(spool.PendingBytes(0, total_size, &full) == total_size && full);
  Check(spool.PendingBytes(0, total_size + 1, &full) == total_size && !full);
  Check(spool.PendingBytes(1, 1024, &full) == total_size - first_size && !full);
  full = true;
  Check(spool.PendingBytes(2, 1024, &full) == 0 && !full);
  full = true;
  Check(spool.PendingBytes(0, 0, &full) == 0 && !full);
  for (uint64_t limit : std::vector<uint64_t>{1, 500, first_size, total_size - 1, total_size, total_size + 1})
    for (uint64_t after : std::vector<uint64_t>{0, 1, 2})
    {
      bool read_full = false, pending_full = false;
      auto records = spool.ReadAfter(after, limit, &read_full);
      uint64_t pending = spool.PendingBytes(after, limit, &pending_full);
      Check(read_full == pending_full && records.empty() == (pending == 0));
    }
}

void Capacity()
{
  Temp temp;
  Spool spool(temp.path, "source", 1, 50);
  Check(spool.Append("f", 0, "x") == 1);
  Fails([&] { spool.Append("f", 1, ""); });
  Check(spool.Bytes() == 50 && spool.LastSequence() == 1);
  Fails([&] { spool.Append("", 1, std::string(256ULL << 20, 'x')); });
  Check(spool.LastSequence() == 1);
}

void Recovery()
{
  for (int cut : {1, 47, 49, 60})
  {
    Temp temp;
    uint64_t prefix;
    {
      Spool spool(temp.path, "source", 1, LIMIT);
      spool.Append("f", 1, "first");
      prefix = spool.Bytes();
      spool.Append("f", 2, std::string(100, 'x'));
    }
    auto file = temp.Segments()[0];
    Check(truncate(file.c_str(), prefix + cut) == 0);
    {
      Spool spool(temp.path, "source", 1, LIMIT);
      Check(spool.LastSequence() == 1 && spool.Bytes() == prefix && Size(file) == prefix);
      Check(spool.Append("f", 3, "replacement") == 2);
    }
    Spool spool(temp.path, "source", 1, LIMIT);
    Check(spool.Last().payload == "replacement");
  }
  for (off_t offset : {off_t(8), off_t(32), off_t(49)})
  {
    Temp temp;
    { Spool spool(temp.path, "source", 1, LIMIT); spool.Append("f", 1, "payload"); }
    auto file = temp.Segments()[0];
    uint64_t before = Size(file);
    Flip(file, offset);
    Fails([&] { Spool spool(temp.path, "source", 1, LIMIT); });
    Check(Size(file) == before);
  }
}

void Sequences()
{
  Temp empty;
  { Spool spool(empty.path, "source", 9, LIMIT); Check(spool.LastSequence() == 8); }
  {
    Spool spool(empty.path, "source", 20, LIMIT);
    Check(spool.Append("f", 1, "x") == 20);
  }
  Temp duplicate;
  {
    Spool spool(duplicate.path, "source", 1, LIMIT);
    spool.Append("f", 1, "x");
    spool.Append("f", 2, "y");
  }
  auto file = duplicate.Segments()[0];
  int fd = open(file.c_str(), O_RDWR | O_NOFOLLOW);
  Check(fd >= 0);
  char record[50];
  Check(pread(fd, record, sizeof(record), 0) == sizeof(record));
  Check(pwrite(fd, record, sizeof(record), sizeof(record)) == sizeof(record));
  Check(close(fd) == 0);
  Fails([&] { Spool spool(duplicate.path, "source", 1, LIMIT); });
  Temp tail;
  { Spool spool(tail.path, "source", 1, LIMIT); spool.Append("f", 1, "x"); }
  std::string name = tail.path + "/spool-00000000000000000002.log";
  fd = open(name.c_str(), O_WRONLY | O_CREAT | O_EXCL, 0600);
  Check(fd >= 0 && close(fd) == 0);
  {
    Spool spool(tail.path, "source", 1, LIMIT);
    Check(spool.LastSequence() == 1 && spool.Append("f", 2, "y") == 2);
  }
  Spool spool(tail.path, "source", 1, LIMIT);
  Check(spool.LastSequence() == 2);
}

void Collection()
{
  Temp temp;
  const std::string large(9ULL << 20, 'x');
  uint64_t after_discard = 0;
  {
    Spool spool(temp.path, "source", 1, LIMIT);
    spool.Append("f", 1, "small");
    spool.Append("f", 2, large);
    spool.Append("f", 3, large);
    spool.Append("f", 4, large);
    Check(temp.Segments().size() == 3);
    const uint64_t index_before = spool.IndexBytes();
    spool.DiscardThrough(1);
    Check(temp.Segments().size() == 3);
    Check(spool.IndexBytes() == index_before);
    spool.DiscardThrough(2);
    Check(temp.Segments().size() == 2 && spool.ReadAfter(0, LIMIT)[0].sequence == 3);
    // A dropped segment has to give its entries back, and a decrement that went below zero would
    // show up as a figure near 2^64 rather than as a small one.
    Check(spool.IndexBytes() < index_before);
    spool.DiscardThrough(100);
    Check(temp.Segments().size() == 1 && spool.Bytes() == 48 + 1 + large.size());
    Check(spool.Records() == 1);
    after_discard = spool.IndexBytes();
  }
  {
    Spool spool(temp.path, "source", 2, LIMIT);
    // Reopening rebuilds the index from the segment files; the rebuilt figure has to match what the
    // incremental increments and decrements left behind, or every restart publishes a different
    // number and a wrong decrement heals itself invisibly.
    Check(spool.LastSequence() == 4);
    Check(spool.Records() == 1 && spool.IndexBytes() == after_discard);
    Check(spool.Append("f", 5, "small") == 5);
    Check(spool.IndexBytes() > after_discard);
  }
  auto file = temp.Segments()[0];
  Check(rename(file.c_str(), (temp.path + "/spool-00000000000000000002.log").c_str()) == 0);
  Fails([&] { Spool spool(temp.path, "source", 1, LIMIT); });
}

void NonfinalTail()
{
  Temp temp;
  {
    Spool spool(temp.path, "source", 1, LIMIT);
    spool.Append("f", 1, std::string(9ULL << 20, 'x'));
    spool.Append("f", 2, std::string(9ULL << 20, 'x'));
  }
  auto file = temp.Segments()[0];
  Check(truncate(file.c_str(), Size(file) - 1) == 0);
  Fails([&] { Spool spool(temp.path, "source", 1, LIMIT); });
}

void Security()
{
  Temp target, alias;
  Check(symlink(target.path.c_str(), (alias.path + "/link").c_str()) == 0);
  Fails([&] { Spool spool(alias.path + "/link/", "source", 1, LIMIT); });
  Check(target.Files().empty());
  Temp temp;
  { Spool spool(temp.path, "source", 1, LIMIT); spool.Append("f", 1, "payload"); }
  auto file = temp.Segments()[0];
  Check(chmod(file.c_str(), 0644) == 0);
  Fails([&] { Spool spool(temp.path, "source", 1, LIMIT); });
  Check(chmod(file.c_str(), 0600) == 0);
  std::string backup = temp.path + "/backup";
  Check(rename(file.c_str(), backup.c_str()) == 0);
  Check(symlink(backup.c_str(), file.c_str()) == 0);
  Fails([&] { Spool spool(temp.path, "source", 1, LIMIT); });
  Check(Size(backup) == 56);
  Check(unlink(file.c_str()) == 0);
  Check(rename(backup.c_str(), file.c_str()) == 0);
  Check(unlink((temp.path + "/identity").c_str()) == 0);
  Fails([&] { Spool spool(temp.path, "source", 1, LIMIT); });
  Check(Size(file) == 56);
}

uint64_t DiskBytes(const Temp &temp)
{
  uint64_t total = 0;
  for (const auto &segment : temp.Segments()) total += Size(segment);
  return total;
}

void LargeRecord()
{
  Temp temp;
  const std::string payload((5ULL << 20) + 13, 'q');
  {
    Spool spool(temp.path, "source", 1, LIMIT);
    spool.Append("bin.001", 10, "small");
    spool.Append("bin.001", 20, payload);
    spool.Append("bin.001", 30, "tail");
  }
  Spool reopened(temp.path, "source", 1, LIMIT);
  auto records = reopened.ReadAfter(0, LIMIT);
  Check(records.size() == 3 && records[1].payload == payload && records[2].payload == "tail");
}

void ReadBuffer()
{
  Temp temp;
  const std::string large((5ULL << 20) + 13, 'q');
  const std::string small(1000, 's');
  Spool spool(temp.path, "source", 1, LIMIT);
  for (int i = 0; i < 50; ++i) spool.Append("bin.001", 10 + i, small);
  spool.ReuseReadBuffer(true);
  auto records = spool.ReadAfter(0, LIMIT);
  Check(records.size() == 50 && records.back().payload == small);
  Check(spool.ReadBufferRuns() == 1 && spool.ReadBufferShrinks() == 0);
  Check(spool.ReadBufferHeld() >= 50 * small.size());
  spool.Append("bin.001", 100, large);
  spool.Append("bin.001", 110, "tail");
  records = spool.ReadAfter(50, LIMIT);
  Check(records.size() == 2 && records[0].payload == large && records[1].payload == "tail");
  Check(spool.ReadBufferRuns() == 2 && spool.ReadBufferShrinks() == 1);
  Check(spool.ReadBufferHeld() < (4ULL << 20));
  Check(spool.ReadBufferCapacity() > large.size());
  records = spool.ReadAfter(0, LIMIT);
  Check(records.size() == 52 && records[50].payload == large && records[51].payload == "tail" &&
        records[49].payload == small);
  Check(spool.ReadBufferRuns() == 3 && spool.ReadBufferShrinks() == 2);
  records = spool.ReadAfter(0, 20 * 1100);
  Check(!records.empty() && records.size() < 50 && records.front().payload == small);
  Check(spool.ReadBufferShrinks() == 2 && spool.ReadBufferHeld() > 0);
  spool.ReuseReadBuffer(false);
  records = spool.ReadAfter(0, LIMIT);
  Check(records.size() == 52 && spool.ReadBufferRuns() == 4);
}

void ConcurrentDiscard()
{
  Temp temp;
  Spool spool(temp.path, "source", 1, LIMIT);
  const std::string payload(1ULL << 20, 'd');
  constexpr int RECORDS = 60;
  std::atomic<bool> done{false};
  std::atomic<uint64_t> read{0};
  std::thread writer([&] {
    for (int i = 0; i < RECORDS; i += 3)
    {
      std::vector<SpoolRecord> batch(3, SpoolRecord{0, "bin.001", uint64_t(i), payload});
      spool.AppendBatch(batch);
    }
    done = true;
  });
  std::thread second([&] {
    while (!done) spool.Append("bin.002", 1, "x");
  });
  uint64_t sequence = 0;
  auto drain = [&](bool wait) {
    for (;;)
    {
      auto records = spool.ReadAfter(sequence, 6ULL << 20);
      if (records.empty())
      {
        if (!wait || done.load()) return;
        std::this_thread::yield();
        continue;
      }
      sequence = records.back().sequence;
      read += records.size();
      spool.DiscardThrough(sequence);
    }
  };
  drain(true);
  writer.join();
  second.join();
  drain(false);
  Check(read == spool.LastSequence() && sequence == spool.LastSequence());
  Check(spool.Bytes() == DiskBytes(temp));
}

void Concurrent()
{
  Temp temp;
  Spool spool(temp.path, "source", 1, LIMIT);
  std::atomic<bool> done{false}, ok{true};
  std::thread reader([&] {
    try
    {
      while (!done)
      {
        auto records = spool.ReadAfter(0, LIMIT);
        for (size_t i = 0; i < records.size(); ++i)
          if (records[i].sequence != i + 1 || records[i].payload != "payload") ok = false;
        spool.Last(); spool.Bytes(); spool.LastSequence(); spool.DiscardThrough(0);
      }
    }
    catch (...) { ok = false; }
  });
  try { for (int i = 0; i < 100; ++i) spool.Append("f", i, "payload"); }
  catch (...) { done = true; reader.join(); throw; }
  done = true;
  reader.join();
  Check(ok && spool.LastSequence() == 100);
}
}

int main()
{
  try
  {
    Normal(); ReadBudgets(); IndexBytes(); PendingBytes(); Layouts(); LargeRecord(); ReadBuffer(); ConcurrentDiscard(); Capacity(); Recovery(); Sequences(); Collection(); NonfinalTail(); Security(); Concurrent();
    std::cout << "spool tests passed\n";
    return 0;
  }
  catch (const std::exception &error)
  {
    std::cerr << error.what() << '\n';
    return 1;
  }
}
