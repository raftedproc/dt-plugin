#include "spool.h"
#include "events.h"
#include "crc32.h"
#include <chrono>
#include <cstdio>
#include <cstring>
#include <random>
#include <zlib.h>
using namespace myduck::cdc;
using Clock = std::chrono::steady_clock;
static double Us(Clock::time_point a) { return std::chrono::duration<double, std::micro>(Clock::now() - a).count(); }
static void Put(std::string &s, uint64_t v, unsigned n) { for (unsigned i = 0; i < n; ++i) s.push_back(char(v >> (8 * i))); }
static std::string Event(unsigned type, const std::string &body, bool format = false)
{
  std::string e;
  Put(e, 1700000000, 4); e.push_back(char(type)); Put(e, 1, 4); Put(e, 19 + body.size() + 4, 4); Put(e, 1000, 4); Put(e, 0, 2);
  e += body;
  Put(e, Crc32(e), 4);
  (void)format;
  return e;
}
static std::string Format()
{
  std::string b; b.push_back(4); b.push_back(0);
  std::string version = "10.11.6-MariaDB-log"; version.resize(50, '\0'); b += version;
  Put(b, 0, 4); b.push_back(19);
  std::string post(170, '\0');
  post[1] = 13; post[18] = 8; post[22] = 8; post[23] = 8; post[24] = 8; post[29] = 10; post[30] = 10; post[31] = 10;
  b += post; b.push_back(1);
  return Event(15, b, true);
}
static std::string Map()
{
  std::string b; Put(b, 77, 6); Put(b, 1, 2);
  b.push_back(6); b += "sbtest"; b.push_back(0); b.push_back(7); b += "sbtest1"; b.push_back(0);
  b.push_back(4); b.push_back(3); b.push_back(3); b.push_back(char(254)); b.push_back(char(254));
  b.push_back(4); b.push_back(char(254)); b.push_back(120); b.push_back(char(254)); b.push_back(60);
  b.push_back(0);
  return Event(19, b);
}
static std::string Image(std::mt19937_64 &rng)
{
  std::string r; r.push_back(0); Put(r, rng() % 10000000, 4); Put(r, rng() % 10000000, 4);
  r.push_back(120); for (int i = 0; i < 120; ++i) r.push_back('0' + rng() % 10);
  r.push_back(60); for (int i = 0; i < 60; ++i) r.push_back('0' + rng() % 10);
  return r;
}
static std::string Rows(unsigned type, std::mt19937_64 &rng)
{
  std::string b; Put(b, 77, 6); Put(b, 1, 2); b.push_back(4); b.push_back(0x0f);
  if (type == 24) b.push_back(0x0f);
  b += Image(rng);
  if (type == 24) b += Image(rng);
  return Event(type, b);
}
int main(int argc, char **argv)
{
  const size_t n = argc > 1 ? atoi(argv[1]) : 300000;
  std::mt19937_64 rng(42);
  std::string format = Format();
  std::string gtid_body; Put(gtid_body, 5, 8); Put(gtid_body, 0, 4); gtid_body.push_back(12); gtid_body.append(6, '\0');
  std::vector<SpoolRecord> records;
  size_t bytes = 0;
  for (size_t i = 0; i < n; ++i)
  {
    std::string t = format;
    t += Event(162, gtid_body);
    for (unsigned type : {24u, 24u, 25u, 23u}) { t += Map(); t += Rows(type, rng); }
    std::string xid; Put(xid, i, 8); t += Event(16, xid);
    bytes += t.size();
    records.push_back({0, "mariadb-bin.000123", 4 + i, std::move(t)});
  }
  printf("transactions %zu, payload %.0f bytes each (format event %zu bytes)\n", n, double(bytes) / n, format.size());
  {
    std::string blob; for (size_t i = 0; i < std::min<size_t>(20000, n); ++i) blob += records[i].payload;
    auto a = Clock::now(); uint32_t x = 0; for (int r = 0; r < 5; ++r) x ^= Crc32(blob);
    double us = Us(a); printf("Crc32 (cdc/crc32.h)   %7.2f GB/s  (%u)\n", blob.size() * 5 / us / 1000, x);
    a = Clock::now(); unsigned long z = 0; for (int r = 0; r < 5; ++r) z ^= crc32(0, (const Bytef *)blob.data(), blob.size());
    us = Us(a); printf("zlib crc32            %7.2f GB/s  (%lu)\n", blob.size() * 5 / us / 1000, z);
    a = Clock::now(); uint64_t c = 0; for (int r = 0; r < 5; ++r) { uint64_t h = 0; const char *p = blob.data(); for (size_t i = 0; i + 8 <= blob.size(); i += 8) { uint64_t w; memcpy(&w, p + i, 8); h = __builtin_ia32_crc32di(h, w); } c ^= h; }
    us = Us(a); printf("CRC32C instruction    %7.2f GB/s  (%lu)\n", blob.size() * 5 / us / 1000, (unsigned long)c);
  }
  system("rm -rf /tmp/opencode/bench/front/spool");
  Spool spool("/tmp/opencode/bench/front/spool", "id", 1, 1ULL << 40);
  {
    auto a = Clock::now();
    std::vector<SpoolRecord> group; size_t group_bytes = 0;
    for (auto &r : records)
    {
      group_bytes += 48 + r.source_file.size() + r.payload.size();
      group.push_back(r);
      if (group_bytes >= (4u << 20)) { spool.AppendBatch(group); group.clear(); group_bytes = 0; }
    }
    if (!group.empty()) spool.AppendBatch(group);
    printf("spool AppendBatch      %6.2f us per transaction (4 MiB groups, tmpfs, includes one copy into the group)\n", Us(a) / n);
  }
  std::vector<std::vector<SpoolRecord>> batches;
  {
    auto a = Clock::now(); uint64_t seq = 0; size_t got = 0;
    for (;;) { auto b = spool.ReadAfter(seq, 32u << 20); if (b.empty()) break; seq = b.back().sequence; got += b.size(); batches.push_back(std::move(b)); }
    printf("spool ReadAfter        %6.2f us per transaction (32 MiB batches, %zu read)\n", Us(a) / got, got);
  }
  {
    auto a = Clock::now(); uint64_t seq = 0; size_t reads = 0, got = 0;
    for (int i = 0; i < 20; ++i) { auto b = spool.ReadAfter(seq, 11u << 20); got += b.size(); ++reads; }
    printf("one wasted re-read of an 11 MiB pending batch: %6.2f ms\n", Us(a) / reads / 1000);
  }
  TableSelection selection("sbtest.*", 0);
  {
    auto a = Clock::now(); size_t statements = 0;
    for (auto &b : batches) for (auto &r : b) statements += DecodeEffects(r.payload, "", &selection).statements.size();
    printf("DecodeEffects filtered %6.2f us per transaction (%zu statements)\n", Us(a) / n, statements);
  }
  {
    auto a = Clock::now(); size_t statements = 0;
    for (auto &b : batches) for (auto &r : b) statements += DecodeEffects(r.payload, "sbtest").statements.size();
    printf("DecodeEffects legacy   %6.2f us per transaction (%zu statements)\n", Us(a) / n, statements);
  }
  {
    auto a = Clock::now(); size_t events = 0;
    for (auto &b : batches) for (auto &r : b) events += Events(r.payload).size();
    printf("Events() split only    %6.2f us per transaction (%zu events)\n", Us(a) / n, events);
  }
  {
    auto a = Clock::now(); size_t k = 0;
    for (auto &b : batches) for (auto &r : b) { k += FormatKey(r.payload.substr(0, format.size())).size(); }
    printf("FormatKey per record   %6.2f us per transaction\n", Us(a) / n);
  }
  return 0;
}
