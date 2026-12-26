#include "ddl_recovery.h"
#include "spool.h"

#include <algorithm>
#include <cstdlib>
#include <fstream>
#include <functional>
#include <memory>
#include <stdexcept>
#include <string>
#include <sys/stat.h>
#include <unistd.h>

using namespace myduck::cdc;

static void Need(bool value)
{
  if (!value) throw std::runtime_error("DDL recovery test failed");
}
static void Reject(const std::function<void()> &f)
{
  try { f(); } catch (const std::runtime_error &) { return; }
  throw std::runtime_error("ambiguous DDL recovery was accepted");
}
int main()
{
  for (const auto &op : {"CREATE", "ALTER", "DROP", "RENAME", "TRUNCATE"})
  {
    Need(RecoveryAction(op, true, "a", "", "b", "c", "b", "c") == DdlRecoveryAction::Confirm);
    Reject([&] { RecoveryAction(op, true, "a", "", "b", "c", "wrong", "c"); });
    Need(RecoveryAction(op, false, "a", "", "", "", "a", "") == DdlRecoveryAction::Execute);
  }
  Need(RecoveryAction("DROP", false, "a", "", "", "", "", "") == DdlRecoveryAction::Confirm);
  Need(RecoveryAction("RENAME", false, "a", "", "", "", "", "a") == DdlRecoveryAction::Confirm);
  Need(RecoveryAction("TRUNCATE", false, "a", "", "", "", "a", "") == DdlRecoveryAction::Execute);
  Need(RecoveryAction("CREATE", false, "", "", "", "", "a", "") == DdlRecoveryAction::Compare);
  Reject([] { RecoveryAction("CREATE", false, "b", "", "", "", "a", ""); });
  Need(RecoveryAction("ALTER", false, "a", "", "", "", "b", "") == DdlRecoveryAction::Compare);
  Reject([] { RecoveryAction("ALTER", false, "a", "", "", "", "", ""); });
  Need(RecoveryAction("ALTER", false, "a", "", "", "", "", "b") == DdlRecoveryAction::Compare);
  Reject([] { RecoveryAction("ALTER", false, "a", "", "", "", "a", "b"); });
  Need(LastCell("2:ab3:x:y") == "x:y" && LastCell("").empty());
  Reject([] { LastCell("9:ab"); });
  Reject([] { LastCell("ab"); });
  Need(NeutralSequences(JoinTables({"Vid", "Vnextval('a.s1')", "x"})) ==
       NeutralSequences(JoinTables({"Vid", "Vnextval('other.sequence')", "x"})));
  Need(NeutralSequences("2:ab") == "2:ab" && NeutralSequences(JoinTables({"V1"})) != NeutralSequences(JoinTables({"V2"})));
  const auto described = [](const std::vector<std::string> &columns, const std::string &definition) {
    std::vector<std::string> cells;
    for (const auto &column : columns)
      for (size_t start = 0, end; start <= column.size(); start = end + 1)
      {
        end = std::min(column.find(' ', start), column.size());
        cells.push_back(column.substr(start, end - start));
      }
    cells.push_back(definition);
    return JoinTables(cells);
  };
  const auto before = described({"Vid VINT VNO Vnextval('a')", "Va VINT VYES VNULL"}, "old");
  const auto copy = described({"Vid VINT VNO Vnextval('b')", "Va VINT VYES N"}, "old");
  const auto altered = described({"Vid VINT VNO Vnextval('b')", "Va VINT VYES N", "Vb VINT VYES V5"}, "new");
  const auto added = [&](const std::string &a, const std::string &b, const std::string &definition = "new") {
    return AlterApplied(before, copy, altered, described({"Vid VINT VNO Vnextval('a')", a, b}, definition));
  };
  Need(added("Va VINT VYES VNULL", "Vb VINT VYES V5"));
  Need(added("Va VINT VYES N", "Vb VINT VYES V5"));
  Need(!added("Va VINT VYES V1", "Vb VINT VYES V5") && !added("Va VINT VYES VNULL", "Vb VINT VYES V6"));
  Need(!added("Va VINT VNO VNULL", "Vb VINT VYES V5") && !added("Va VINT VYES VNULL", "Vb VTEXT VYES V5"));
  Need(!added("Va VINT VYES VNULL", "Vc VINT VYES V5") && !added("Va VINT VYES VNULL", "Vb VINT VYES V5", "other"));
  Need(!AlterApplied(before, copy, altered, before) && !AlterApplied(before, before + "1:x", altered, altered));
  Need(!AlterApplied(before, described({"Vid VINT VNO N"}, "old"), altered, altered));
  Reject([] { RecoveryAction("RENAME", false, "a", "", "", "", "a", "a"); });
  Need(RecoveryAction("CREATE", false, "", "", "", "", "a", "", true) == DdlRecoveryAction::Finish);
  Need(RecoveryAction("ALTER", false, "a", "", "", "", "b", "", true) == DdlRecoveryAction::Finish);
  Need(RecoveryAction("CREATE", false, "", "", "", "", "", "", true) == DdlRecoveryAction::Execute);
  Need(RecoveryAction("ALTER", false, "a", "", "", "", "a", "", true) == DdlRecoveryAction::Execute);
  Need(RecoveryAction("TRUNCATE", false, "a", "", "", "", "a", "", true) == DdlRecoveryAction::Execute);
  Need(RecoveryAction("DROP", false, "a", "", "", "", "", "", true) == DdlRecoveryAction::Confirm);
  Need(RecoveryAction("RENAME", false, "a", "", "", "", "", "a", true) == DdlRecoveryAction::Confirm);
  Need(RecoveryAction("ALTER", true, "a", "", "b", "", "b", "", true) == DdlRecoveryAction::Confirm);
  Reject([] { RecoveryAction("ALTER", true, "a", "", "b", "", "c", "", true); });

  using Tables = std::vector<std::string>;
  Need(SwappedTables({"a", "", "b"}, {{0, 1}, {2, 0}, {1, 2}}) == Tables{"b", "", "a"});
  Need(SwappedTables({"a", "", "b"}, {{0, 1}, {2, 0}}) == Tables{"b", "a", ""});
  Reject([] { SwappedTables({"", "", "b"}, {{0, 1}, {2, 0}, {1, 2}}); });
  Reject([] { SwappedTables({"a", "x", "b"}, {{0, 1}, {2, 0}, {1, 2}}); });
  Reject([] { SwappedTables({"a", "", "b"}, {{0, 2}, {2, 0}}); });
  Need(JoinTables({"ab", ""}) != JoinTables({"a", "b"}));
  Need(SwapRecoveryAction(true, false, "same", "same", "same") == DdlRecoveryAction::Execute);
  Need(SwapRecoveryAction(false, true, "same", "same", "same") == DdlRecoveryAction::Finish);
  Reject([] { SwapRecoveryAction(true, true, "same", "same", "same"); });
  Reject([] { SwapRecoveryAction(false, false, "same", "same", "same"); });
  Reject([] { SwapRecoveryAction(true, false, "a", "b", "b"); });
  Reject([] { SwapRecoveryAction(false, true, "a", "b", "a"); });

  auto text = DdlMarkerText("id", "s", 7, "f", 4, "ALTER TABLE `t` ADD c INT", "a", "");
  Need(text != DdlMarkerText("id", "s", 8, "f", 4, "ALTER TABLE `t` ADD c INT", "a", ""));
  Need(text != DdlMarkerText("id", "s", 7, "f", 4, "ALTER TABLE `t` ADD c INT", "b", ""));
  Need(text != DdlMarkerText("other", "s", 7, "f", 4, "ALTER TABLE `t` ADD c INT", "a", ""));
  Need(DdlMarkerText("ab", "c", 1, "", 4, "", "", "") != DdlMarkerText("a", "bc", 1, "", 4, "", "", ""));
  const char *tmp = std::getenv("TMPDIR");
  std::string pattern = std::string(tmp && *tmp ? tmp : "/tmp") + "/ddl-marker-XXXXXX";
  Need(mkdtemp(&pattern[0]) != nullptr);
  const std::string base = pattern;
  const std::string spool_path = base + "/spool";
  {
    auto spool = std::make_unique<Spool>(spool_path, "id", 1, 1 << 20);
    const DdlMarkerDirectory dir{spool->DirectoryFd(), spool_path};
    const std::string path = DdlMarkerPath(spool_path);
    Need(ClearDdlMarker(dir).empty());
    Need(!DdlMarkerMatches(dir, text));
    Need(WriteDdlMarker(dir, text));
    Need(DdlMarkerMatches(dir, text));
    Need(!DdlMarkerMatches(dir, DdlMarkerText("id", "s", 8, "f", 4, "ALTER TABLE `t` ADD c INT", "a", "")));
    std::ofstream(path, std::ios::trunc) << text.substr(0, text.size() - 1);
    Need(!DdlMarkerMatches(dir, text));
    std::ofstream(path, std::ios::trunc) << text << "x";
    Need(!DdlMarkerMatches(dir, text));
    Need(WriteDdlMarker(dir, text));
    Need(DdlMarkerMatches(dir, text));

    Need(chmod(path.c_str(), 0644) == 0);
    Need(!DdlMarkerMatches(dir, text));
    Need(!WriteDdlMarker(dir, text));
    Need(chmod(path.c_str(), 0600) == 0);
    const std::string hard = base + "/hard";
    Need(link(path.c_str(), hard.c_str()) == 0);
    Need(!DdlMarkerMatches(dir, text));
    Need(!WriteDdlMarker(dir, "other"));
    Need(unlink(hard.c_str()) == 0);
    Need(DdlMarkerMatches(dir, text));

    Need(chmod(spool_path.c_str(), 0777) == 0);
    Need(!DdlMarkerMatches(dir, text));
    Need(!WriteDdlMarker(dir, text + "x"));
    Need(ClearDdlMarker(dir).find("cannot use " + spool_path + ": ") == 0);
    Need(chmod(spool_path.c_str(), 0700) == 0);
    Need(DdlMarkerMatches(dir, text));

    Need(ClearDdlMarker(dir).empty());
    Need(!DdlMarkerMatches(dir, text));
    Need(ClearDdlMarker(dir).empty());
    Need(mkdir(path.c_str(), 0700) == 0);
    const std::string error = ClearDdlMarker(dir);
    Need(error.find("cannot remove " + path + ": ") == 0 && error.size() > path.size() + 16);
    Need(rmdir(path.c_str()) == 0);
    const std::string elsewhere = base + "/elsewhere";
    std::ofstream(elsewhere) << text;
    Need(symlink(elsewhere.c_str(), path.c_str()) == 0);
    Need(!WriteDdlMarker(dir, text));
    Need(!DdlMarkerMatches(dir, text));
    Need(ClearDdlMarker(dir).empty());
    Need(access(elsewhere.c_str(), F_OK) == 0 && unlink(elsewhere.c_str()) == 0);

    const std::string moved = base + "/moved";
    Need(rename(spool_path.c_str(), moved.c_str()) == 0);
    Need(mkdir(spool_path.c_str(), 0700) == 0);
    std::ofstream(path) << text;
    Need(chmod(path.c_str(), 0600) == 0);
    Need(!DdlMarkerMatches(dir, text));
    Need(ClearDdlMarker(dir).empty());
    Need(access(path.c_str(), F_OK) == 0);
    Need(unlink(path.c_str()) == 0);
    Need(WriteDdlMarker(dir, text));
    Need(DdlMarkerMatches(dir, text));
    Need(access(path.c_str(), F_OK) != 0 && access(DdlMarkerPath(moved).c_str(), F_OK) == 0);
    Need(rmdir(spool_path.c_str()) == 0);
    Need(rename(moved.c_str(), spool_path.c_str()) == 0);

    spool.reset();
    spool = std::make_unique<Spool>(spool_path, "id", 1, 1 << 20);
    Need(DdlMarkerMatches({spool->DirectoryFd(), spool_path}, text));
    Need(ClearDdlMarker({spool->DirectoryFd(), spool_path}).empty());
  }
  Need(unlink((spool_path + "/identity").c_str()) == 0);
  Need(rmdir(spool_path.c_str()) == 0);
  Need(rmdir(base.c_str()) == 0);

  auto schema = " (id int, v varchar(80) DEFAULT ' AUTO_INCREMENT=19') ENGINE=DUCKDB";
  Need(SchemaDefinition(std::string("CREATE TABLE `t`") + schema + " AUTO_INCREMENT=42", "t") == schema);
  Need(SchemaDefinition(std::string("CREATE TABLE `a``b`") + schema, "a`b") == schema);
  Need(SchemaDefinition("CREATE TABLE `t` (id int) AUTO_INCREMENT=100 DEFAULT CHARSET=utf8mb4", "t") ==
                       " (id int) DEFAULT CHARSET=utf8mb4");
  Reject([] { SchemaDefinition("CREATE TABLE `wrong` (id int)", "t"); });
  Need(SchemaDefinition("CREATE TABLE `t` (v varchar(20) DEFAULT 'a\\b')", "t") == " (v varchar(20) DEFAULT 'a\\b')");
  Reject([] { SchemaDefinition("CREATE TABLE `t` (v int\\)", "t"); });
  Reject([] { SchemaDefinition("CREATE TABLE `t` (v varchar(20) DEFAULT 'unterminated)", "t"); });
}
