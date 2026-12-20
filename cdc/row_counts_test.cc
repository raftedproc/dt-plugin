#include "events.h"
#include "table_filter.h"

#include <chrono>
#include <iostream>
#include <stdexcept>
#include <string>

using namespace myduck::cdc;

// The counters of the decoder are only useful if they are exact, so the cases below are built the
// way the source writes them: one table map, then row events that carry one or more rows, each row
// one image of a FULL row image table, and an UPDATE carrying two images per row.
//
//   column 1: INT (binlog type 3, no metadata)
//   column 2: VARCHAR(200) (binlog type 15, metadata: 2 bytes of maximum length)

static int step= 0;

static void Need(bool ok)
{
  if (!ok)
    throw std::runtime_error("CDC row-count test failed");
}

static bool Same(const Effects &a, const Effects &b)
{
  if (a.tables.size() != b.tables.size()) return false;
  for (size_t i= 0; i < a.tables.size(); ++i)
    if (a.tables[i].database != b.tables[i].database || a.tables[i].table != b.tables[i].table) return false;
  return a.format == b.format && a.statements == b.statements && a.ddl.database == b.ddl.database &&
         a.ddl.query == b.ddl.query && a.rows.images == b.rows.images && a.rows.changes == b.rows.changes &&
         a.rows.unknown == b.rows.unknown && a.rollback == b.rollback && a.transaction_end == b.transaction_end;
}

static RowShapeCache shapes;

static Effects Decode(const std::string &payload)
{
  auto plain= DecodeEffects(payload, "db");
  Need(Same(plain, DecodeEffects(payload, "db", nullptr, &shapes)));
  return plain;
}

static std::string Event(unsigned type, const std::string &body)
{
  std::string result(19, 0);
  result[4]= type;
  result+= body;
  result.append(4, 0);
  unsigned length= result.size();
  for (unsigned i= 0; i < 4; ++i)
    result[9 + i]= (length >> (8 * i)) & 255;
  return result;
}

// A format description whose last body byte says "checksummed", so that the four trailer bytes of
// every event are skipped exactly as they are on the wire.
static std::string Format()
{
  return Event(15, std::string(1, 1));
}

static std::string Query(const std::string &sql)
{
  std::string body(13, 0);
  body[8]= 2;
  body+= "db";
  body+= '\0';
  body+= sql;
  return Event(2, body);
}

static std::string TableMap(uint64_t id, const std::string &table, const std::string &types,
                            const std::string &metadata)
{
  std::string body(8, 0);
  for (unsigned i= 0; i < 6; ++i)
    body[i]= (id >> (8 * i)) & 255;
  body+= char(2);
  body+= "db";
  body+= '\0';
  body+= char(table.size());
  body+= table;
  body+= '\0';
  body+= char(types.size());
  body+= types;
  body+= char(metadata.size());
  body+= metadata;
  body.append((types.size() + 7) / 8, 0);
  return Event(19, body);
}

// One row of the two columns above: a null bitmap, then the values of the columns it marks present.
static std::string Row(int key, const std::string &text, bool null_text= false)
{
  std::string row(1, null_text ? char(2) : char(0));
  row.append(reinterpret_cast<const char *>(&key), 4);
  if (null_text)
    return row;
  row+= char(text.size());
  row+= text;
  return row;
}

static std::string Rows(unsigned type, uint64_t id, const std::string &rows, bool last= true,
                        const std::string &extra= std::string())
{
  std::string body(8, 0);
  for (unsigned i= 0; i < 6; ++i)
    body[i]= (id >> (8 * i)) & 255;
  if (last)
    body[6]= 1;  // STMT_END
  if (type >= 30)
  {
    // Version 2 events carry an extra-data block between the post-header and the column count,
    // and its first two bytes are its own length.
    body+= char(2 + extra.size());
    body+= '\0';
    body+= extra;
  }
  body+= char(2);  // columns in the row images
  // Each image names the columns it carries: one bitmap for an INSERT or a DELETE, two for an
  // UPDATE. Both columns are present, so the two low bits are set.
  body+= char(0x03);
  if (type == 24 || type == 31)
    body+= char(0x03);
  body+= rows;
  return Event(type, body);
}

static int Run()
{
  const std::string types= std::string(1, char(3)) + char(15);
  const std::string metadata= std::string(1, char(200)) + char(0);
  auto map= TableMap(7, "t", types, metadata);
  auto text= std::string(1, 1);  // unused, keeps the compiler from warning about the signature

  // Three rows in one INSERT event: three images, three changes.
  step= 1;
  auto insert= Format() + map + Rows(23, 7, Row(1, "a") + Row(2, "bb") + Row(3, "ccc"));
  auto insert_counts= Decode(insert).rows;
  Need(insert_counts.images == 3);
  Need(insert_counts.changes == 3);
  Need(insert_counts.unknown == 0);

  // One row in a DELETE event: one image, one change.
  step= 2;
  auto remove= Format() + map + Rows(25, 7, Row(4, "d"));
  auto remove_counts= Decode(remove).rows;
  Need(remove_counts.images == 1 && remove_counts.changes == 1 && remove_counts.unknown == 0);

  // An UPDATE of two rows carries the old and the new image of each: four images, two changes.
  step= 3;
  auto update= Format() + map +
               Rows(24, 7, Row(1, "a") + Row(1, "aa") + Row(2, "b") + Row(2, "bb"));
  auto update_counts= Decode(update).rows;
  Need(update_counts.images == 4);
  Need(update_counts.changes == 2);
  Need(update_counts.unknown == 0);

  // A null value has no bytes of its own: the bitmap decides, not the length.
  step= 4;
  auto nulls= Format() + map + Rows(23, 7, Row(9, "", true) + Row(10, "x"));
  auto null_counts= Decode(nulls).rows;
  Need(null_counts.images == 2 && null_counts.changes == 2 && null_counts.unknown == 0);

  // The version 2 events of a newer source carry the same rows behind an extra-data block.
  step= 5;
  auto v2= Format() + map + Rows(31, 7, Row(1, "a") + Row(1, "aa"), true, std::string(1, 0x55));
  auto v2_counts= Decode(v2).rows;
  Need(v2_counts.images == 2 && v2_counts.changes == 1 && v2_counts.unknown == 0);

  // Two events in one transaction add up.
  step= 6;
  auto two= Format() + map + Rows(23, 7, Row(1, "a"), false) + Rows(23, 7, Row(2, "b"));
  auto two_counts= Decode(two).rows;
  Need(two_counts.images == 2 && two_counts.changes == 2 && two_counts.unknown == 0);

  // A column type the walker cannot step over is not guessed: the event is counted as unknown and
  // in neither of the other two, and the next event is still counted.
  auto unsupported= TableMap(8, "u", std::string(1, char(242)), std::string());
  step= 7;
  auto skipped= Format() + unsupported + Rows(23, 8, Row(1, "a"), false) + Rows(23, 8, Row(2, "b"));
  auto skipped_counts= Decode(skipped).rows;
  Need(skipped_counts.images == 0 && skipped_counts.changes == 0 && skipped_counts.unknown == 2);

  // A truncated row image is a wrong geometry wherever it comes from, and is counted the same way.
  step= 8;
  auto truncated= Format() + map + Rows(23, 7, Row(1, "a").substr(0, 3));
  auto truncated_counts= Decode(truncated).rows;
  Need(truncated_counts.images == 0 && truncated_counts.unknown == 1);

  // Bytes left over past the last row image mean the walk stepped wrong: published as unknown.
  step= 9;
  auto trailing= Format() + map + Rows(23, 7, Row(1, "a") + std::string(1, char(9)));
  auto trailing_counts= Decode(trailing).rows;
  Need(trailing_counts.images == 0 && trailing_counts.unknown == 1);

  // No row event at all: nothing counted, nothing unknown.
  step= 10;
  auto empty= Decode(Format() + Query("COMMIT")).rows;
  Need(empty.images == 0 && empty.changes == 0 && empty.unknown == 0);

  step= 12;
  auto narrow_types= std::string(1, char(3));
  auto narrow= TableMap(7, "t2", narrow_types, std::string());
  auto narrow_row= [](int key) {
    std::string row(1, 0);
    row.append(reinterpret_cast<const char *>(&key), 4);
    return row;
  };
  auto narrow_rows= [&](const std::string &rows) {
    std::string body(8, 0);
    body[0]= 7;
    body[6]= 1;
    body+= char(1);
    body+= char(0x01);
    body+= rows;
    return Event(23, body);
  };
  Decode(insert);
  auto rebound= Decode(Format() + narrow + narrow_rows(narrow_row(1) + narrow_row(2)));
  Need(rebound.rows.images == 2 && rebound.rows.changes == 2 && rebound.rows.unknown == 0);
  Need(Decode(insert).rows.images == 3);
  auto twice= Decode(Format() + map + Rows(23, 7, Row(1, "a"), true) + narrow + narrow_rows(narrow_row(5)));
  auto twice_counted= CountRows(Format() + map + Rows(23, 7, Row(1, "a"), true) + narrow + narrow_rows(narrow_row(5)));
  Need(twice.rows.images == twice_counted.images && twice.rows.unknown == twice_counted.unknown);

  step= 13;
  auto images_of= [&](uint64_t id, const std::string &table_types, const std::string &table_metadata,
                      const std::string &values, unsigned images) {
    std::string body(8, 0);
    body[0]= char(id);
    body[6]= 1;
    body+= char(table_types.size());
    body+= char((1u << table_types.size()) - 1);
    for (unsigned image= 0; image < images; ++image)
    {
      body+= char(0);
      body+= values;
    }
    return Decode(Format() + TableMap(id, "w" + std::to_string(id), table_types, table_metadata) +
                  Event(23, body)).rows;
  };
  auto key_value= [](int key) { return std::string(reinterpret_cast<const char *>(&key), 4); };
  const std::string integer(1, char(3));

  const std::string long_text(130, 'x');
  const std::string short_text(60, 'y');
  auto sysbench= images_of(21, integer + integer + char(254) + char(254),
                           std::string("\xEE\xE0\xFE\xF0", 4),
                           key_value(1) + key_value(2) + char(130) + char(0) + long_text + char(60) + short_text, 2);
  Need(sysbench.images == 2 && sysbench.changes == 2 && sysbench.unknown == 0);

  step= 14;
  auto decimal= images_of(22, integer + char(246), std::string("\x14\x04", 2),
                          key_value(1) + std::string(10, char(0x80)), 2);
  Need(decimal.images == 2 && decimal.changes == 2 && decimal.unknown == 0);

  step= 15;
  auto bits= images_of(23, integer + char(16) + char(16), std::string("\x00\x02\x02\x01", 4),
                       key_value(1) + std::string(2, char(1)) + std::string(2, char(1)), 2);
  Need(bits.images == 2 && bits.changes == 2 && bits.unknown == 0);

  step= 16;
  auto fractional= images_of(24, integer + char(18) + char(17) + char(19), std::string("\x06\x03\x00", 3),
                             key_value(1) + std::string(8, char(1)) + std::string(6, char(1)) +
                                 std::string(3, char(1)),
                             2);
  Need(fractional.images == 2 && fractional.changes == 2 && fractional.unknown == 0);

  step= 17;
  auto real_numbers= images_of(25, integer + char(4) + char(5) + char(15), std::string("\x04\x08\x2C\x01", 4),
                               key_value(1) + std::string(4, char(1)) + std::string(8, char(1)) + char(2) + char(0) +
                                   "ab",
                               2);
  Need(real_numbers.images == 2 && real_numbers.changes == 2 && real_numbers.unknown == 0);

  // A table the selection excludes is not counted even when its table map has a column type the
  // walker cannot step over: it is material for the spool only, not an unknown event.
  step= 18;
  const TableSelection only_t("db.t", 0);
  auto excluded_map= TableMap(9, "x", integer + char(140), std::string(1, char(0)));
  auto filtered= CountRows(Format() + map + excluded_map + Rows(23, 9, Row(5, "e"), false) + Rows(23, 7, Row(6, "f")),
                           &only_t);
  Need(filtered.images == 1 && filtered.changes == 1 && filtered.unknown == 0);

  // A version 2 event whose extra-data length points outside the event, or below its own two
  // bytes, is counted as unknown instead of being walked or thrown out of the counter.
  step= 19;
  auto bad_extra= [&](unsigned char low, unsigned char high) {
    auto event= Rows(30, 7, Row(7, "g"));
    event[27]= char(low);
    event[28]= char(high);
    return CountRows(Format() + map + event);
  };
  auto past= bad_extra(0xFF, 0x7F);
  Need(past.unknown == 1 && past.images == 0);
  auto short_extra= bad_extra(0, 0);
  Need(short_extra.unknown == 1 && short_extra.images == 0);
  for (auto low : {static_cast<unsigned char>(0xFF), static_cast<unsigned char>(0)})
  {
    auto event= Rows(30, 7, Row(7, "g"));
    event[27]= char(low);
    event[28]= char(low == 0 ? 0 : 0x7F);
    RowShapeCache shapes;
    auto single= DecodeEffects(Format() + map + event, "db", nullptr, &shapes).rows;
    Need(single.unknown == 1 && single.images == 0);
  }

  // An image that leaves a column out of its column bitmap is a partial image the walk cannot step
  // over by the table map, so the event is counted as unknown even when its bytes happen to fit.
  step= 20;
  auto partial= Rows(23, 7, Row(8, "h"));
  partial[28]= char(0x01);
  auto partial_counts= CountRows(Format() + map + partial);
  Need(partial_counts.unknown == 1 && partial_counts.images == 0);

  // The table maps of one statement end with it: a table id the next statement binds to another
  // table is looked up in the new map, so an excluded table is not counted under the old one.
  step= 21;
  auto rebound_id= CountRows(Format() + map + Rows(23, 7, Row(9, "i")) + TableMap(7, "x", types, metadata) +
                              Rows(23, 7, Row(10, "j")),
                          &only_t);
  Need(rebound_id.images == 1 && rebound_id.changes == 1 && rebound_id.unknown == 0);

  // Many statements on one table followed by many on another stay linear: the maps of each
  // statement are dropped at its end.
  step= 22;
  std::string statements;
  const int statement_count= 20000;
  auto other_map= TableMap(8, "u", types, metadata);
  for (int i= 0; i < statement_count; ++i)
    statements+= map + Rows(23, 7, Row(i, "k"));
  for (int i= 0; i < statement_count; ++i)
    statements+= other_map + Rows(23, 8, Row(i, "l"));
  const auto many_started= std::chrono::steady_clock::now();
  auto many= CountRows(Format() + statements);
  const auto many_ms= std::chrono::duration_cast<std::chrono::milliseconds>(
      std::chrono::steady_clock::now() - many_started).count();
  Need(many.changes == uint64_t(2 * statement_count) && many.unknown == 0);
  std::cout << "40000 one-row statements counted in " << many_ms << " ms" << std::endl;

  // The single-pass counter follows the same rules.
  step= 23;
  {
    RowShapeCache shapes;
    auto single_partial= DecodeEffects(Format() + map + partial, "db", nullptr, &shapes).rows;
    Need(single_partial.unknown == 1 && single_partial.images == 0);
    const auto single_started= std::chrono::steady_clock::now();
    auto single_many= DecodeEffects(Format() + statements, "db", nullptr, &shapes).rows;
    const auto single_ms= std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - single_started).count();
    Need(single_many.changes == uint64_t(2 * statement_count) && single_many.unknown == 0);
    std::cout << "40000 one-row statements decoded and counted in one pass in " << single_ms << " ms" << std::endl;
  }

  // What the counting pass costs. One INSERT event of 5000 rows is decoded many times over, so the
  // per-row figure is the marginal cost of the walk itself, and it is printed next to the cost of
  // the decode it rides on and next to the cost of one steady_clock reading pair.
  step= 11;
  std::string bulk;
  for (int i= 0; i < 5000; ++i)
    bulk+= Row(i, "value");
  auto payload= Format() + map + Rows(23, 7, bulk);
  const uint64_t rows_per_payload= 5000;
  const int rounds= 20;
  auto measure= [&](const char *name, auto &&body) {
    const auto started= std::chrono::steady_clock::now();
    for (int i= 0; i < rounds; ++i)
      body();
    const auto us= std::chrono::duration_cast<std::chrono::nanoseconds>(
        std::chrono::steady_clock::now() - started).count();
    std::cout << name << ": " << (us / double(rounds) / double(rows_per_payload)) << " ns per row"
              << std::endl;
    return us;
  };
  RowCounts counted;
  measure("count", [&] { counted= CountRows(payload); });
  Need(counted.images == rows_per_payload && counted.changes == rows_per_payload);
  measure("decode+count", [&] { DecodeEffects(payload, "db"); });
  RowShapeCache bulk_shapes;
  measure("decode+count single pass", [&] { DecodeEffects(payload, "db", nullptr, &bulk_shapes); });
  auto small= Format() + Query("BEGIN") + map + Rows(24, 7, Row(1, "a") + Row(1, "aa")) + Query("COMMIT");
  const int transactions= 20000;
  auto per_transaction= [&](const char *name, RowShapeCache *cache) {
    const auto started= std::chrono::steady_clock::now();
    uint64_t images= 0;
    for (int i= 0; i < transactions; ++i)
      images+= DecodeEffects(small, "db", nullptr, cache).rows.images;
    const auto ns= std::chrono::duration_cast<std::chrono::nanoseconds>(
        std::chrono::steady_clock::now() - started).count();
    Need(images == uint64_t(transactions) * 2);
    std::cout << name << ": " << (ns / double(transactions)) << " ns per transaction" << std::endl;
  };
  RowShapeCache small_shapes;
  per_transaction("small transaction decode+count", nullptr);
  per_transaction("small transaction decode+count single pass", &small_shapes);
  // One reading per iteration, summed so that the loop cannot be optimised away.
  const int readings= rounds * 1000;
  uint64_t sink= 0;
  const auto clock_started= std::chrono::steady_clock::now();
  for (int i= 0; i < readings; ++i)
    sink+= uint64_t(std::chrono::steady_clock::now().time_since_epoch().count());
  const auto clock_ns= std::chrono::duration_cast<std::chrono::nanoseconds>(
      std::chrono::steady_clock::now() - clock_started).count();
  std::cout << "steady_clock reading: " << (clock_ns / double(readings)) << " ns (sink "
            << (sink != 0 ? "kept" : "empty") << ")" << std::endl;
  (void)text;
  return 0;
}

int main()
{
  try
  {
    return Run();
  }
  catch (const std::exception &e)
  {
    std::cerr << "step " << step << ": " << e.what() << std::endl;
    return 1;
  }
}
