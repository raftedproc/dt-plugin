#pragma once

#include "events.h"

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
    if (type == 16 || type == 2)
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

// A flush is counted when its COMMIT returned and the stage was cleared, not when it was handed to
// the committer: the committer runs asynchronously, so a launch is not a finished unit of work. The
// flushes that were sent and the flushes that failed are reported separately from the committed
// ones, together with the input batches that went into each group, so that flushes per second and
// batches per flush are ratios of one and the same set of operations.
struct FlushCounters
{
  uint64_t flushes= 0;            // committed flushes: COMMIT returned, the stage is released
  uint64_t batches= 0;            // input batches covered by the committed flushes
  uint64_t max_batches= 0;        // largest input batch count of one committed flush
  uint64_t submitted= 0;          // flushes handed to the committer, committed or not
  uint64_t failed= 0;             // submitted flushes whose COMMIT or stage cleanup failed
  uint64_t submitted_batches= 0;  // input batches covered by the submitted flushes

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

// One worker's share of an injection phase: how long its slice took and how much CPU time the
// worker thread burned while it ran.
struct InjectionWorker
{
  uint64_t busy_us= 0;
  uint64_t cpu_us= 0;
};

// One completed injection phase: the slices were submitted to the workers and every worker has
// finished. wall_us is the phase itself, wait_us is the part of it the applying thread spent
// blocked in Worker::Wait() and is therefore contained in wall_us, not a second measurement of the
// same work.
struct InjectionPhase
{
  uint64_t wall_us= 0;
  uint64_t wait_us= 0;
  uint64_t cpu_us= 0;
  uint64_t busy_us= 0;
  uint64_t slowest_us= 0;
  uint64_t slices= 0;
};

// Builds a phase from the per-worker measurements, so the published pair cannot contradict itself:
// busy_us is the sum of the slice durations and slowest_us their maximum, hence
// busy_us >= slowest_us by construction. A wait longer than the phase is a clock artefact and is
// clamped, so that wait_us <= wall_us always holds.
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
