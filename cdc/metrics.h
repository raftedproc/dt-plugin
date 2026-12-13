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

// The volume the reader and the decoder see, as one block. Every figure is monotone, and the
// nesting between them is the first thing a reader checks: an UPDATE of a FULL image row is two
// row images and one change, so row_events >= row_changes always holds, and the unknown counter
// is outside both of them - a row event the decoder could not step over is not measured, and
// adding it to either total would turn an absence of measurement into a number.
struct VolumeCounters
{
  uint64_t transactions= 0;         // spool records received from the source
  uint64_t row_events= 0;           // row images in the binlog
  uint64_t row_events_unknown= 0;   // row events whose geometry the decoder could not step over
  uint64_t row_changes= 0;          // logical changes: an UPDATE of one row is one
  uint64_t payload_bytes= 0;        // payload of the records, as the spool stores it
  uint64_t framed_bytes= 0;         // 48 + file name + payload: what the spool writes to disk
  uint64_t staged_statement_bytes= 0;  // bytes of the statements the applier hands to the engine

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
  bool Consistent() const
  {
    return row_events >= row_changes && framed_bytes >= payload_bytes &&
           payload_bytes >= 0 && staged_statement_bytes >= 0;
  }
};

// What one flush of the stage path costs, as the engine reports it: the rows that went into the
// stage, the keys the winner selection kept and the target rows the merge touched. Keys are a set
// and rows are not, which is what makes stage_rows / keys the collapse factor of the batch.
struct FlushVolume
{
  uint64_t flushes= 0;
  uint64_t stage_rows= 0;          // rows written into stage tables, both paths
  uint64_t stage_rows_in_flush= 0; // the ones the last merge consumed
  uint64_t keys= 0;                // distinct keys of the last merge
  uint64_t keys_total= 0;          // sum over the merges
  uint64_t rows_deleted= 0;
  uint64_t rows_inserted= 0;
  uint64_t rows_deleted_unknown= 0;

  // A flush that selected its winners in memory reports the keys it kept; one that merged
  // materialised stage tables in SQL has no key count to give, and then the gauge of the last
  // measurement is left alone instead of being replaced by a guess.
  void Merge(uint64_t rows_of_flush, uint64_t distinct_keys, uint64_t deleted, uint64_t inserted,
             uint64_t deleted_unknown)
  {
    ++flushes;
    stage_rows+= rows_of_flush;
    stage_rows_in_flush= rows_of_flush;
    if (distinct_keys)
    {
      keys= distinct_keys;
      keys_total+= distinct_keys;
    }
    rows_deleted+= deleted;
    rows_inserted+= inserted;
    rows_deleted_unknown+= deleted_unknown;
  }
  // A key that was staged at least once cannot have fewer rows than keys, so the cumulative pair
  // has to stay ordered; a build that breaks it has counted keys it did not stage. The gauge of
  // one flush is comparable only with the rows of the same flush, so it is not checked here.
  bool Consistent() const { return keys_total <= stage_rows; }
};

// Records received but not yet applied, as one gauge. A monitor reads it between two publication
// epochs and subtracts nothing: applied can never overtake received, so a negative figure would
// mean the two were read at different instants, and that is reported as zero rather than as an
// unsigned wrap.
inline uint64_t BacklogRecords(uint64_t received, uint64_t applied)
{
  return applied <= received ? received - applied : 0;
}

// The publication epoch. One increment per completed publication of the status block, under the
// same lock that writes the block, so a monitor that reads the epoch before and after a snapshot
// can tell a torn block (the two differ) from a clean one (they match). It never wraps in practice
// and it never goes backwards, which is what the monotonicity check of the model needs.
class StatusEpoch
{
public:
  uint64_t Publish() { return ++epoch_; }
  uint64_t Value() const { return epoch_; }

private:
  uint64_t epoch_= 0;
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
