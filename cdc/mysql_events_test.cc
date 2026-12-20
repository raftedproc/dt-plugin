#include "events.h"

#include <functional>
#include <stdexcept>
#include <string>
#include <vector>

using namespace myduck::cdc;

static const char *const kFormat=
    "2e0c276b0f010000007b0000007f00000001000400382e342e3133000000000000000000000000000000000000000000"
    "00000000000000000000000000000000000000000000000000000013000d0008000000000400040000006300041a0800"
    "0000000000020000000a0a0a2a2a001234000a2800000192723e94";

static const char *const kPreviousGtids=
    "2e0c276b230100000047000000c600000080000100000000000000ec6fad11fbfe11f1a3e8fe81022750490100000000"
    "00000001000000000000000b0000000000000073dc59c4";

static const char *const kGtid=
    "2e0c276b21010000004f00000015010000000000ec6fad11fbfe11f1a3e8fe81022750490b0000000000000002000000"
    "00000000000100000000000000415f9d91046306fc3d011d3a01006e08a674";

static const char *const kBegin=
    "2e0c276b0201000000470000005c010000080011000000000000000000001d000000000000012000a045000000000603"
    "7374640408000800ff0012ff0000424547494e4ad4b042";

static const char *const kMap=
    "2e0c276b13010000003b0000009701000000005800000000000100036170700002743100040303fefe04eee0fef00001"
    "01000203fcff00d4d35eb4";

static const char *const kWrite=
    "2e0c276b1e010000004d000000e401000000005800000000000100020004ff0001000000010000000100610178000200"
    "0000020000000100620179000300000003000000010063017a38e75e3b";

static const char *const kXid=
    "2e0c276b10010000001f0000000302000000002b0000000000000077e335fd";

static const char *const kUpdateGtid=
    "2e0c276b21010000004f00000052020000000000ec6fad11fbfe11f1a3e8fe81022750490c0000000000000002010000"
    "000000000002000000000000002d8c9d91046306fc39011d3a0100eebb02dc";

static const char *const kUpdateBegin=
    "2e0c276b020100000050000000a20200000800110000000000000000000026000000000000012000a045000000000603"
    "7374640408000800ff0009010000000000000012ff0000424547494e05cbd830";

static const char *const kUpdateMap=
    "2e0c276b13010000003b000000dd02000000005800000000000100036170700002743100040303fefe04eee0fef00001"
    "01000203fcff00e4fa578b";

static const char *const kUpdate=
    "2e0c276b1f01000000400000001d03000000005800000000000100020004ffff00020000000200000001006201790002"
    "0000000c00000001006201799bc184b3";

static const char *const kUpdateXid=
    "2e0c276b10010000001f0000003c03000000002c00000000000000a9c324d7";

static const char *const kDdlGtid=
    "2e0c276b21010000004d000000aa040000000001ec6fad11fbfe11f1a3e8fe81022750490e0000000000000002030000"
    "00000000000400000000000000c94b9e91046306e31d3a0100a0d903c8";

static const char *const kDdl=
    "2e0c276b02010000009600000040050000000011000000000000000000002e000000000000012000a045000000000603"
    "7374640408000800ff000c0161707000112e0000000000000012ff00130000435245415445205441424c45206170702e"
    "74322028696420424947494e54204e4f54204e554c4c205052494d415259204b45592c20762056415243484152283230"
    "2929a292ef77";

static const char *const kJsonGtid=
    "590c276b21010000004f0000003e030000000000ec6fad11fbfe11f1a3e8fe8102275049100000000000000002010000"
    "0000000000020000000000000065543794046306fc0f021d3a01004697c31d";

static const char *const kJsonBegin=
    "590c276b02010000004f0000008d0300000800130000000000000000000025000000000000012000a045000000000603"
    "7374640408000800ff00050653595354454d12ff0000424547494ee34df9d2";

static const char *const kJsonMap=
    "590c276b130100000069000000f603000000005a000000000001000361707000057479706573001603010209080405f6"
    "1211130a0d0ffefcfc0ffefe10f51604080c04060302c800fe2802021000f701f801020104feff3f0102a8800207fcff"
    "00033f043fa827f8de";

static const char *const kJsonWrite=
    "590c276b1e01000000e9000000df04000000005a00000000000100020016ffffff00000001000000fbe8fd00ee85ffff"
    "ffffffffffff0000c03f00000000000002407f439eb1fb2d99bba6a2cc01e2406b2658400d7a7f3747b23fd40f7e2cc3"
    "90c5b8c391e282acc390c2b8c390c2b2c390c2b5c391e2809a20c3a2c593e2809c20c3b0c5b8cb9ce282ac0361626309"
    "006c6f6e67207465787406005c30626c6f620300ff10020502aa300000000002002f0012000100130001000214000c2d"
    "00617303001900050100050200000d0001000c000b000100040000620178feff3f020000008f23bcfb";

static const char *const kJsonXid=
    "590c276b10010000001f000000fe040000000039000000000000006c36432f";

static const char *const kAnonymousGtid=
    "de10276b220100000050000000ee00000000000000000000000000000000000000000000000000000000000002000000"
    "0000000000010000000000000096d142d9046306fdf71a211d3a0100a919d84b";

static const char *const kMariadbFormat=
    "1419276b0f01000000fd000000010100000000040031332e322e312d4d6172696144422d756275323430342d6c6f6700"
    "00000000000000000000000000000000000000000000000000000013380d000800120004040404120000e500041a0800"
    "0000080808020000000a0a1e0000000000000a0a0a000000000000000000000000000000000000000000000000000000"
    "000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000"
    "000000000000000000000000000000000000000000000000000000000000000000000000000000000000000004130400"
    "0d0808080a0a0a0901c95e82d3";

static void Need(bool ok)
{
  if (!ok) throw std::runtime_error("CDC MySQL event test failed");
}

static void Reject(const std::function<void()> &f, const std::string &message)
{
  try { f(); }
  catch (const std::runtime_error &error)
  {
    if (std::string(error.what()).find(message) != std::string::npos) return;
    throw std::runtime_error(std::string("CDC MySQL event test: unexpected rejection: ") + error.what());
  }
  throw std::runtime_error("CDC MySQL event test expected rejection: " + message);
}

static std::string Bytes(const char *hex)
{
  std::string out;
  auto nibble= [](char c) { return c <= '9' ? c - '0' : c - 'a' + 10; };
  for (const char *p= hex; p[0] && p[1]; p+= 2) out+= char(nibble(p[0]) << 4 | nibble(p[1]));
  return out;
}

static uint32_t Crc(const std::string &bytes)
{
  uint32_t crc= 0xffffffff;
  for (unsigned char byte : bytes)
  {
    crc^= byte;
    for (unsigned i= 0; i < 8; ++i) crc= (crc >> 1) ^ ((crc & 1) ? 0xedb88320 : 0);
  }
  return ~crc;
}

static std::string Seal(std::string event)
{
  for (unsigned i= 0; i < 4; ++i) event[9 + i]= (event.size() >> (8 * i)) & 255;
  const uint32_t crc= Crc(event.substr(0, event.size() - 4));
  for (unsigned i= 0; i < 4; ++i) event[event.size() - 4 + i]= (crc >> (8 * i)) & 255;
  return event;
}

static std::string Query(const std::string &like, const std::string &sql)
{
  const size_t status= static_cast<unsigned char>(like[30]) | size_t(static_cast<unsigned char>(like[31])) << 8;
  const size_t database= 32 + status + static_cast<unsigned char>(like[27]) + 1;
  return Seal(like.substr(0, database) + sql + std::string(4, 0));
}

static std::string WithVersion(std::string format, const std::string &version)
{
  format.replace(21, 50, std::string(50, '\0'));
  format.replace(21, version.size(), version);
  auto input= format.substr(0, format.size() - 4);
  input[17]&= ~1;
  const uint32_t crc= Crc(input);
  for (unsigned i= 0; i < 4; ++i) format[format.size() - 4 + i]= (crc >> (8 * i)) & 255;
  return format;
}

int main()
{
  const auto format= Bytes(kFormat), gtid= Bytes(kGtid), begin= Bytes(kBegin), map= Bytes(kMap),
             write= Bytes(kWrite), xid= Bytes(kXid);
  Need(Crc(gtid.substr(0, gtid.size() - 4)) == EventLength(gtid.data() + gtid.size() - 4));
  Need(static_cast<unsigned char>(Bytes(kPreviousGtids)[4]) == 35 && static_cast<unsigned char>(gtid[4]) == 33);

  TableSelection app("app.*", 0), other("other.*", 0);
  const auto insert= format + gtid + begin + map + write + xid;
  auto selected= DecodeEffects(insert, "", &app);
  Need(selected.format == format && selected.transaction_end && !selected.rollback && selected.ddl.query.empty());
  Need(selected.statements == std::vector<std::string>{map + write});
  Need(selected.tables.size() == 1 && selected.tables[0].database == "app" && selected.tables[0].table == "t1");
  Need(selected.rows.images == 3 && selected.rows.changes == 3 && selected.rows.unknown == 0);
  RowShapeCache shapes;
  auto cached= DecodeEffects(insert, "", &app, &shapes);
  Need(cached.statements == selected.statements && cached.rows.images == 3);

  auto legacy= DecodeEffects(insert, "app");
  Need(!legacy.rollback && legacy.statements == std::vector<std::string>{map + write});
  Need(legacy.tables.size() == 1 && legacy.tables[0].table == "t1");

  auto excluded= DecodeEffects(insert, "", &other);
  Need(excluded.transaction_end && excluded.statements.empty() && excluded.tables.empty());

  const auto update= format + Bytes(kUpdateGtid) + Bytes(kUpdateBegin) + Bytes(kUpdateMap) + Bytes(kUpdate) +
                     Bytes(kUpdateXid);
  auto updated= DecodeEffects(update, "", &app);
  Need(updated.transaction_end && updated.statements.size() == 1);
  Need(updated.rows.images == 2 && updated.rows.changes == 1);

  const auto ddl= format + Bytes(kDdlGtid) + Bytes(kDdl);
  auto created= DecodeEffects(ddl, "", &app);
  Need(created.transaction_end && created.statements.empty());
  Need(created.ddl.query == "CREATE TABLE app.t2 (id BIGINT NOT NULL PRIMARY KEY, v VARCHAR(20))");
  auto legacy_ddl= DecodeEffects(ddl, "app");
  Need(legacy_ddl.ddl.query == created.ddl.query && legacy_ddl.statements.empty());

  Reject([&] { DecodeEffects(format + gtid + gtid + begin + map + write + xid, "", &app); }, "malformed MySQL GTID");
  Reject([&] { DecodeEffects(format + begin + gtid + map + write + xid, "", &app); }, "malformed MySQL GTID");
  Reject([&] { DecodeEffects(format + gtid + begin + Bytes(kDdl), "", &app); }, "mixed or non-DDL query");
  auto truncated= Seal(gtid.substr(0, 19 + 20) + std::string(4, 0));
  Reject([&] { DecodeEffects(format + truncated + begin + map + write + xid, "", &app); }, "malformed MySQL GTID");
  Reject([&] { DecodeEffects(format + truncated + begin + map + write + xid, "app"); }, "malformed MySQL GTID");
  const auto anonymous= Bytes(kAnonymousGtid);
  Need(static_cast<unsigned char>(anonymous[4]) == 34);
  Need(DecodeEffects(format + anonymous + begin + map + write + xid, "", &app).statements.size() == 1);
  Need(DecodeEffects(format + anonymous + begin + map + write + xid, "app").statements.size() == 1);

  const auto xa= format + gtid + Query(begin, "XA START 'demo'");
  Reject([&] { DecodeEffects(xa, "", &app); }, "XA is unsupported");
  Reject([&] { DecodeEffects(xa, "app"); }, "XA is unsupported");

  const auto json= format + Bytes(kJsonGtid) + Bytes(kJsonBegin) + Bytes(kJsonMap) + Bytes(kJsonWrite) +
                   Bytes(kJsonXid);
  Reject([&] { DecodeEffects(json, "", &app); }, "MySQL JSON columns are unsupported");
  Reject([&] { DecodeEffects(json, "app"); }, "MySQL JSON columns are unsupported");
  auto skipped= DecodeEffects(json, "", &other);
  Need(skipped.transaction_end && skipped.statements.empty());

  Need(MysqlServerVersion("8.4.13") && MysqlServerVersion("8.4.13-log") && MysqlServerVersion("8.0.40-debug"));
  Need(!MysqlServerVersion("13.2.1-MariaDB-ubu2404-log") && !MysqlServerVersion("10.6.18-MariaDB"));
  Need(!MysqlServerVersion("5.5.5-10.11.6-MariaDB") && !MysqlServerVersion("11.4.5-maria-build"));
  Need(!MysqlServerVersion(""));
  Need(MysqlServer("8.4.13", 0xdfffffff) && !MysqlServer("8.4.13", 0xdffffffe));
  Need(!MysqlServer("13.2.1-MariaDB-ubu2404-log", 0x81fffffe) && !MysqlServer("8.0.36", 0x81fffffe));
  Need(!MysqlServer("13.2.1-MariaDB-ubu2404-log", 0xdfffffff) && !MysqlServer("", 0xdfffffff));
  const auto real_maria= Bytes(kMariadbFormat);
  Need(Crc(real_maria.substr(0, real_maria.size() - 4)) == EventLength(real_maria.data() + real_maria.size() - 4));
  Need(MysqlFormat(format) && MysqlFormat(WithVersion(format, "8.4.13-log")));
  Need(!MysqlFormat(WithVersion(format, "11.4.5-MariaDB-log")) && !MysqlFormat(format.substr(0, 60)));
  Need(!MysqlFormat(gtid) && !MysqlFormat(real_maria) && !MysqlFormat(WithVersion(real_maria, "8.0.36")));
  for (const auto &maria : {real_maria, WithVersion(real_maria, "8.0.36"), WithVersion(format, "11.4.5-MariaDB-log")})
  {
    Reject([&] { DecodeEffects(maria + gtid + begin + map + write + xid, "", &app); },
           "unsupported selected event type 33");
    Reject([&] { DecodeEffects(maria + gtid + begin + map + write + xid, "app"); }, "unsupported event type 33");
    Reject([&] { DecodeEffects(maria + anonymous + begin + map + write + xid, "app"); }, "unsupported event type 34");
    auto maria_xa= DecodeEffects(maria + Query(begin, "XA START 'demo'"), "app");
    Need(maria_xa.ddl.query == "XA START 'demo'" && maria_xa.statements.empty());
    const auto maria_json= maria + begin + Bytes(kJsonMap) + Bytes(kJsonWrite) + Bytes(kJsonXid);
    auto maria_selected= DecodeEffects(maria_json, "", &app);
    Need(maria_selected.transaction_end && maria_selected.statements.size() == 1);
    auto maria_legacy= DecodeEffects(maria_json, "app");
    Need(maria_legacy.statements.size() == 1 && maria_legacy.tables.size() == 1);
  }
  return 0;
}
