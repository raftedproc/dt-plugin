#pragma once

#include "events.h"

#include <chrono>
#include <cstdint>
#include <deque>
#include <string>
#include <vector>

namespace myduck::cdc
{

struct EventTimes
{
  uint64_t oldest= 0;
  uint64_t commit= 0;
};

inline EventTimes PayloadTimes(const std::string &payload)
{
  EventTimes result;
  for (const auto &event : Events(payload))
  {
    unsigned type= static_cast<unsigned char>(event[4]);
    if (type == 15 || type == 4)
      continue;
    uint64_t timestamp= EventLength(event.data());
    if (timestamp && (!result.oldest || timestamp < result.oldest))
      result.oldest= timestamp;
    if (type == 16 || type == 2 || type == 255)
      result.commit= timestamp;
  }
  return result;
}

inline std::string PendingAge(uint64_t records, uint64_t oldest, uint64_t now)
{
  if (!records)
    return "0";
  if (!oldest)
    return "UNKNOWN";
  return std::to_string(now > oldest ? now - oldest : 0);
}

inline std::string ApplyLag(bool connected, uint64_t records, uint64_t oldest, uint64_t now)
{
  return connected ? PendingAge(records, oldest, now) : "UNKNOWN";
}

class PendingMetrics
{
  struct Entry
  {
    uint64_t sequence;
    uint64_t bytes;
    EventTimes times;
  };
  std::deque<Entry> entries;
  std::deque<Entry> oldest;
  uint64_t bytes= 0;

public:
  void Add(uint64_t sequence, uint64_t size, EventTimes times)
  {
    entries.push_back({sequence, size, times});
    bytes+= size;
    while (!oldest.empty() && times.oldest && oldest.back().times.oldest >= times.oldest)
      oldest.pop_back();
    if (times.oldest)
      oldest.push_back({sequence, size, times});
  }

  uint64_t AppliedThrough(uint64_t sequence)
  {
    uint64_t commit= 0;
    while (!entries.empty() && entries.front().sequence <= sequence)
    {
      bytes-= entries.front().bytes;
      if (entries.front().times.commit)
        commit= entries.front().times.commit;
      entries.pop_front();
    }
    while (!oldest.empty() && oldest.front().sequence <= sequence)
      oldest.pop_front();
    return commit;
  }

  uint64_t Records() const { return entries.size(); }
  uint64_t Bytes() const { return bytes; }
  uint64_t Oldest() const { return oldest.empty() ? 0 : oldest.front().times.oldest; }
};

struct FlushCounters
{
  uint64_t flushes= 0;
  uint64_t batches= 0;
  uint64_t max_batches= 0;
  uint64_t submitted= 0;
  uint64_t failed= 0;
  uint64_t submitted_batches= 0;

  void Submit(uint64_t input_batches)
  {
    ++submitted;
    submitted_batches+= input_batches;
  }
  void Commit(uint64_t input_batches)
  {
    ++flushes;
    batches+= input_batches;
    if (input_batches > max_batches)
      max_batches= input_batches;
  }
  void Fail() { ++failed; }
};

struct VolumeCounters
{
  uint64_t transactions= 0;
  uint64_t row_events= 0;
  uint64_t row_events_unknown= 0;
  uint64_t row_changes= 0;
  uint64_t payload_bytes= 0;
  uint64_t framed_bytes= 0;
  uint64_t staged_statement_bytes= 0;

  void Receive(uint64_t payload, uint64_t framed)
  {
    ++transactions;
    payload_bytes+= payload;
    framed_bytes+= framed;
  }
  void Decode(const RowCounts &rows)
  {
    row_events+= rows.images;
    row_changes+= rows.changes;
    row_events_unknown+= rows.unknown;
  }
  void Stage(uint64_t statement_bytes) { staged_statement_bytes+= statement_bytes; }
};

inline uint64_t BacklogRecords(uint64_t received, uint64_t applied)
{
  return applied <= received ? received - applied : 0;
}

class StatusEpoch
{
public:
  uint64_t Publish() { return ++epoch_; }
  uint64_t Value() const { return epoch_; }

private:
  uint64_t epoch_= 0;
};

inline uint64_t StagedBytes(uint64_t statement_bytes, uint64_t rows)
{
  constexpr uint64_t row_overhead = 128;
  return statement_bytes + rows * row_overhead;
}

struct InjectionWorker
{
  uint64_t busy_us= 0;
  uint64_t cpu_us= 0;
};

struct InjectionSpan
{
  uint64_t wall_us= 0;
  uint64_t wait_us= 0;
};

inline InjectionSpan InjectionSpanFromFinish(std::chrono::steady_clock::time_point submitted,
                                             std::chrono::steady_clock::time_point wait_started,
                                             const std::vector<std::chrono::steady_clock::time_point> &finished)
{
  InjectionSpan span;
  std::chrono::steady_clock::time_point last= submitted;
  for (const auto &moment : finished)
    if (moment > last)
      last= moment;
  span.wall_us= uint64_t(std::chrono::duration_cast<std::chrono::microseconds>(last - submitted).count());
  if (last > wait_started)
    span.wait_us= uint64_t(std::chrono::duration_cast<std::chrono::microseconds>(last - wait_started).count());
  if (span.wait_us > span.wall_us)
    span.wait_us= span.wall_us;
  return span;
}

struct InjectionPhase
{
  uint64_t wall_us= 0;
  uint64_t wait_us= 0;
  uint64_t cpu_us= 0;
  uint64_t busy_us= 0;
  uint64_t slowest_us= 0;
  uint64_t slices= 0;
};

inline InjectionPhase InjectionFromWorkers(uint64_t wall_us, uint64_t wait_us,
                                           const std::vector<InjectionWorker> &workers)
{
  InjectionPhase phase;
  phase.wall_us= wall_us;
  phase.wait_us= wait_us > wall_us ? wall_us : wait_us;
  for (const auto &worker : workers)
  {
    phase.cpu_us+= worker.cpu_us;
    phase.busy_us+= worker.busy_us;
    if (worker.busy_us > phase.slowest_us)
      phase.slowest_us= worker.busy_us;
  }
  phase.slices= workers.size();
  return phase;
}

}
