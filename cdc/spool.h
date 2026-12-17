#pragma once

#include <cstdint>
#include <memory>
#include <string>
#include <vector>

namespace myduck::cdc
{

constexpr uint64_t SPOOL_RECORD_HEADER_BYTES = 48;

struct SpoolRecord
{
  uint64_t sequence = 0;
  std::string source_file;
  uint64_t source_position = 0;
  std::string payload;
};

class Spool
{
public:
  Spool(const std::string &directory, const std::string &identity,
        uint64_t next_sequence, uint64_t max_bytes);
  ~Spool();
  uint64_t Append(const std::string &file, uint64_t pos, const std::string &payload);
  uint64_t AppendBatch(const std::vector<SpoolRecord> &records);
  std::vector<SpoolRecord> ReadAfter(uint64_t sequence, uint64_t max_bytes, bool *full = nullptr);
  void ReuseReadBuffer(bool reuse);
  void ReadBufferStats(uint64_t &reads, uint64_t &reused, uint64_t &bytes);
  size_t ReadBufferCapacity();
  uint64_t ReadBufferRuns() const;
  uint64_t ReadBufferShrinks() const;
  size_t ReadBufferHeld() const;
  uint64_t PendingBytes(uint64_t sequence, uint64_t max_bytes, bool *full = nullptr) const;
  // Resident bytes of the in-memory index. It is charged to the process but to no spool
  // budget, because the budget covers the files only. Entries are released only when a whole
  // segment is discarded, so the figure can stay high while the disk bytes are already small.
  uint64_t IndexBytes() const;
  uint64_t Records() const;
  void DiscardThrough(uint64_t sequence);
  uint64_t Bytes() const;
  uint64_t LastSequence() const;
  SpoolRecord Last() const;

private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};

}
