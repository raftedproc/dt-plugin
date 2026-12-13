#include "metrics.h"
#include "applier.h"

#include <stdexcept>
#include <vector>

using namespace myduck::cdc;

static void Need(bool ok)
{
  if (!ok)
    throw std::runtime_error("CDC metrics test failed");
}

static std::string Event(unsigned type, uint32_t timestamp)
{
  std::string event(19, 0);
  event[4]= type;
  event[9]= 19;
  for (unsigned i= 0; i < 4; ++i)
    event[i]= (timestamp >> (8 * i)) & 255;
  return event;
}

int main()
{
  auto format= Event(15, 4000000000U);
  auto rotate= Event(4, 4000000001U);
  Need(PayloadTimes(format).oldest == 0);
  Need(PayloadTimes(format + rotate).commit == 0);
  auto payload= format + Event(162, 100) + Event(2, 101) + Event(23, 102) + Event(16, 103);
  auto times= PayloadTimes(payload);
  Need(times.oldest == 100 && times.commit == 103);
  auto ddl= PayloadTimes(format + Event(162, 110) + Event(2, 111));
  Need(ddl.oldest == 110 && ddl.commit == 111);
  Need(PayloadTimes(format + Event(23, 120)).commit == 0);
  Need(PayloadTimes(format + Event(16, 0)).oldest == 0);
  Need(PayloadTimes(format + Event(16, 0)).commit == 0);
  auto backwards= PayloadTimes(format + Event(162, 500) + Event(16, 400));
  Need(backwards.oldest == 400 && backwards.commit == 400);
  Need(PayloadTimes(Event(16, 0xabcdef12)).commit == 0xabcdef12);
  bool rejected= false;
  try { PayloadTimes(std::string(18, 0)); }
  catch (const std::runtime_error &) { rejected= true; }
  Need(rejected);
  rejected= false;
  try { auto bad= Event(16, 1); bad[9]= 20; PayloadTimes(bad); }
  catch (const std::runtime_error &) { rejected= true; }
  Need(rejected);

  Need(PendingAge(0, 100, 500) == "0");
  Need(PendingAge(1, 100, 500) == "400");
  Need(PendingAge(1, 0, 500) == "UNKNOWN");
  Need(PendingAge(1, 600, 500) == "0");
  Need(PendingAge(1, 100, 0) == "0");
  Need(ApplyLag(false, 0, 0, 500) == "UNKNOWN");
  Need(ApplyLag(false, 1, 100, 500) == "UNKNOWN");
  Need(ApplyLag(true, 0, 0, 500) == "0");
  Need(ApplyLag(true, 1, 0, 500) == "UNKNOWN");
  Need(ApplyLag(true, 1, 100, 500) == "400");

  PendingMetrics pending;
  pending.Add(41, format.size(), PayloadTimes(format));
  pending.Add(42, payload.size(), times);
  pending.Add(43, 77, ddl);
  Need(pending.Records() == 3);
  Need(pending.Bytes() == format.size() + payload.size() + 77);
  Need(pending.Oldest() == 100);
  Need(pending.AppliedThrough(41) == 0);
  Need(pending.Records() == 2 && pending.Oldest() == 100);
  Need(pending.AppliedThrough(42) == 103);
  Need(pending.Records() == 1 && pending.Bytes() == 77 && pending.Oldest() == 110);
  pending.Add(44, 99, {90, 95});
  Need(pending.Oldest() == 90);
  Need(pending.AppliedThrough(43) == 111);
  Need(pending.Oldest() == 90 && pending.Bytes() == 99);
  pending.Add(45, format.size(), {});
  Need(pending.AppliedThrough(45) == 95);
  Need(pending.Records() == 0 && pending.Bytes() == 0 && pending.Oldest() == 0);
  Need(pending.AppliedThrough(45) == 0);
  pending.Add(46, 1, {80, 81});
  pending.Add(47, 2, {80, 82});
  Need(pending.AppliedThrough(46) == 81 && pending.Oldest() == 80);
  Need(pending.AppliedThrough(47) == 82 && pending.Oldest() == 0);
  for (uint64_t i= 48; i < 10048; ++i)
    pending.Add(i, 3, {i, i});
  Need(pending.AppliedThrough(10046) == 10046);
  Need(pending.Oldest() == 10047 && pending.Bytes() == 3);
  Need(pending.AppliedThrough(10047) == 10047);
  Need(PendingAge(pending.Records(), pending.Oldest(), 20000) == "0");

  // A flush is one unit of work only after its COMMIT returned. The committed figures never move
  // on a launch, and a failed flush is counted once and apart.
  FlushCounters flushed;
  flushed.Submit(3);
  Need(flushed.submitted == 1 && flushed.submitted_batches == 3);
  Need(flushed.flushes == 0 && flushed.batches == 0 && flushed.max_batches == 0);
  flushed.Commit(3);
  Need(flushed.flushes == 1 && flushed.batches == 3 && flushed.max_batches == 3);
  flushed.Submit(1);
  flushed.Commit(1);
  Need(flushed.flushes == 2 && flushed.batches == 4 && flushed.max_batches == 3);
  // A flush of two batches whose COMMIT failed is sent but not committed, and it is counted once.
  flushed.Submit(2);
  flushed.Fail();
  Need(flushed.flushes == 2 && flushed.batches == 4 && flushed.max_batches == 3);
  Need(flushed.submitted == 3 && flushed.failed == 1 && flushed.submitted_batches == 6);
  // Every submitted flush is committed, failed or still in flight, and its batches follow it.
  Need(flushed.submitted == flushed.flushes + flushed.failed);
  Need(flushed.submitted_batches == flushed.batches + 2);
  // A failed flush of nine batches leaves the maximum of the committed flushes alone.
  flushed.Submit(9);
  flushed.Fail();
  Need(flushed.max_batches == 3 && flushed.failed == 2 && flushed.submitted_batches == 15);
  flushed.Submit(5);
  flushed.Commit(5);
  Need(flushed.flushes == 3 && flushed.batches == 9 && flushed.max_batches == 5);
  Need(flushed.submitted == 5 && flushed.failed == 2 && flushed.submitted_batches == 20);
  Need(flushed.submitted == flushed.flushes + flushed.failed);
  Need(flushed.submitted_batches == flushed.batches + 2 + 9);

  // The injection phase contains the applying thread's wait, so the wait can never exceed it, and
  // the workers' durations are a sum whose maximum is one of them.
  auto phase= InjectionFromWorkers(1000, 400, {{600, 500}, {900, 700}, {100, 90}});
  Need(phase.wall_us == 1000 && phase.wait_us == 400);
  Need(phase.cpu_us == 1290 && phase.busy_us == 1600 && phase.slowest_us == 900);
  Need(phase.slices == 3);
  Need(phase.wait_us <= phase.wall_us);
  Need(phase.busy_us >= phase.slowest_us);
  // A wait longer than the phase is a clock artefact: it is clamped instead of published.
  auto clamped= InjectionFromWorkers(500, 800, {{400, 300}});
  Need(clamped.wall_us == 500 && clamped.wait_us == 500);
  Need(clamped.wait_us <= clamped.wall_us);
  // An empty phase publishes zeros: no slices, no CPU time, no slowest worker.
  auto empty= InjectionFromWorkers(0, 0, {});
  Need(empty.wall_us == 0 && empty.wait_us == 0 && empty.cpu_us == 0 &&
       empty.busy_us == 0 && empty.slowest_us == 0 && empty.slices == 0);
  // A worker may burn no CPU time of its own while its slice still takes time: the sum is not a
  // lower bound of the phase.
  auto io= InjectionFromWorkers(900, 0, {{900, 0}, {800, 0}});
  Need(io.cpu_us == 0 && io.busy_us == 1700 && io.slowest_us == 900);

  // One slice without the pipeline gives the applying thread nothing else to do, so its wait is
  // the whole phase rather than a fraction of it.
  auto serial= InjectionFromWorkers(750, 750, {{740, 600}});
  Need(serial.slices == 1 && serial.wait_us == serial.wall_us);
  // The volume block: an UPDATE of a FULL image row is two row images and one change, so the
  // images contain the changes; a payload is never smaller than the bytes it carries, and a row
  // event the decoder could not step over is counted apart from both totals.
  VolumeCounters volume;
  Need(volume.Consistent());
  RowCounts insert_rows;
  insert_rows.images= 3;
  insert_rows.changes= 3;
  volume.Decode(insert_rows);
  RowCounts update_rows;
  update_rows.images= 4;
  update_rows.changes= 2;
  volume.Decode(update_rows);
  RowCounts unknown_rows;
  unknown_rows.unknown= 2;
  volume.Decode(unknown_rows);
  Need(volume.row_events == 7 && volume.row_changes == 5 && volume.row_events_unknown == 2);
  Need(volume.row_events >= volume.row_changes && volume.row_changes >= 0);
  Need(volume.Consistent());
  volume.Receive(100, 148);
  volume.Receive(0, 48);
  Need(volume.transactions == 2 && volume.payload_bytes == 100 && volume.framed_bytes == 196);
  Need(volume.framed_bytes >= volume.payload_bytes);
  volume.Stage(4096);
  Need(volume.staged_statement_bytes == 4096 && volume.Consistent());

  // The stage path: keys are a set and rows are not, so the distinct keys of a flush can never
  // outnumber the stage rows that carried them, and the cumulative pair keeps that order.
  FlushVolume flush;
  Need(flush.Consistent());
  flush.Merge(10, 4, 6, 4, 0);
  Need(flush.flushes == 1 && flush.stage_rows == 10 && flush.stage_rows_in_flush == 10);
  Need(flush.keys == 4 && flush.keys_total == 4 && flush.rows_deleted == 6 && flush.rows_inserted == 4);
  Need(flush.Consistent());
  flush.Merge(6, 3, 2, 3, 1);
  Need(flush.flushes == 2 && flush.stage_rows == 16 && flush.stage_rows_in_flush == 6);
  Need(flush.rows_deleted_unknown == 1);
  Need(flush.Consistent());
  // A flush whose keys were not measured keeps the previous gauge instead of publishing a guess,
  // and the cumulative pair still has to hold: every key that was staged carried at least one row.
  flush.Merge(5, 0, 0, 0, 0);
  Need(flush.keys == 3 && flush.keys_total == 7 && flush.stage_rows == 21);
  Need(flush.stage_rows_in_flush == 5);
  Need(flush.keys_total <= flush.stage_rows);
  Need(flush.Consistent());
  // A measured flush after an unmeasured one moves both the gauge and the sum again.
  flush.Merge(9, 2, 1, 2, 0);
  Need(flush.flushes == 4 && flush.keys == 2 && flush.keys_total == 9 && flush.stage_rows == 30);
  Need(flush.Consistent());

  // The backlog is a gauge of two monotone counters read at one instant: applied never overtakes
  // received, and a pairing that says it did is reported as zero rather than as a wrap.
  Need(BacklogRecords(10, 4) == 6);
  Need(BacklogRecords(10, 10) == 0);
  Need(BacklogRecords(0, 0) == 0);
  Need(BacklogRecords(4, 10) == 0);
  // The published pair never goes backwards, so the gauge is monotone while the apply catches up
  // and reaches zero only when every received record is applied.
  uint64_t received= 0, applied= 0;
  for (uint64_t i= 0; i < 64; ++i)
  {
    received+= 3;
    const uint64_t backlog= BacklogRecords(received, applied);
    Need(backlog == received - applied && backlog <= received);
    if (i % 2)
      applied+= 2;
    Need(BacklogRecords(received, applied) <= backlog || applied >= received);
  }
  applied= received;
  Need(BacklogRecords(received, applied) == 0);

  // The publication epoch grows by one per published block and never repeats, which is what lets a
  // monitor read it before and after a snapshot and tell a torn block from a clean one.
  StatusEpoch epoch;
  Need(epoch.Value() == 0);
  for (uint64_t i= 1; i < 1000; ++i)
    Need(epoch.Publish() == i && epoch.Value() == i);

  ApplyTimings timings;
  timings.AddInjection(serial);
  Need(timings.injection_us == timings.injection_wait_us && timings.injection_us == 750);
  Need(timings.injection_cpu_us == 600 && timings.injection_busy_us == 740);
  Need(timings.injection_slowest_worker_us == 740 && timings.injection_slices == 1);

  // Several phases accumulate, keep the slowest worker as a maximum and keep the wait inside the
  // phase total.
  timings.AddInjection(phase);
  Need(timings.injection_us == 1750 && timings.injection_wait_us == 1150);
  Need(timings.injection_cpu_us == 1890 && timings.injection_busy_us == 2340);
  Need(timings.injection_slowest_worker_us == 900 && timings.injection_slices == 4);
  Need(timings.injection_wait_us <= timings.injection_us);
  Need(timings.injection_busy_us >= timings.injection_slowest_worker_us);
  // A phase that never blocked the applying thread adds wall time without adding wait time.
  timings.AddInjection(InjectionFromWorkers(200, 0, {{180, 170}}));
  Need(timings.injection_us == 1950 && timings.injection_wait_us == 1150);
  Need(timings.injection_slowest_worker_us == 900 && timings.injection_slices == 5);
  // The published deltas are read once and cleared by the applier; adding a zero phase changes
  // nothing, so an idle pass cannot invent work.
  timings.AddInjection(InjectionFromWorkers(0, 0, {}));
  Need(timings.injection_us == 1950 && timings.injection_slices == 5);
  return 0;
}
