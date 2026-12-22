#include "ddl_recovery.h"

#include <cstdlib>
#include <fstream>
#include <functional>
#include <stdexcept>
#include <string>
#include <sys/stat.h>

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
  Reject([] { RecoveryAction("CREATE", false, "", "", "", "", "a", ""); });
  Reject([] { RecoveryAction("ALTER", false, "a", "", "", "", "b", ""); });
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
  Reject([] { RecoveryAction("CREATE", false, "", "", "", "", "a", "", false); });
  Reject([] { RecoveryAction("ALTER", false, "a", "", "", "", "b", "", false); });

  auto text = DdlMarkerText("id", "s", 7, "f", 4, "ALTER TABLE `t` ADD c INT", "a", "");
  Need(text != DdlMarkerText("id", "s", 8, "f", 4, "ALTER TABLE `t` ADD c INT", "a", ""));
  Need(text != DdlMarkerText("id", "s", 7, "f", 4, "ALTER TABLE `t` ADD c INT", "b", ""));
  Need(text != DdlMarkerText("other", "s", 7, "f", 4, "ALTER TABLE `t` ADD c INT", "a", ""));
  Need(DdlMarkerText("ab", "c", 1, "", 4, "", "", "") != DdlMarkerText("a", "bc", 1, "", 4, "", "", ""));
  const char *tmp = std::getenv("TMPDIR");
  std::string pattern = std::string(tmp && *tmp ? tmp : "/tmp") + "/ddl-marker-XXXXXX";
  Need(mkdtemp(&pattern[0]) != nullptr);
  const std::string dir = pattern;
  const std::string path = DdlMarkerPath(dir);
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
  Need(ClearDdlMarker(dir).empty());
  Need(!DdlMarkerMatches(dir, text));
  Need(ClearDdlMarker(dir).empty());
  Need(mkdir(path.c_str(), 0700) == 0);
  const std::string error = ClearDdlMarker(dir);
  Need(error.find("cannot remove " + path + ": ") == 0 && error.size() > path.size() + 16);
  Need(rmdir(path.c_str()) == 0);
  Need(rmdir(dir.c_str()) == 0);
  Need(!WriteDdlMarker(dir, text));
  Need(!DdlMarkerMatches(dir, text));
  Need(ClearDdlMarker(dir).empty());

  auto schema = " (id int, v varchar(80) DEFAULT ' AUTO_INCREMENT=19') ENGINE=DUCKDB";
  Need(SchemaDefinition(std::string("CREATE TABLE `t`") + schema + " AUTO_INCREMENT=42", "t") == schema);
  Need(SchemaDefinition(std::string("CREATE TABLE `a``b`") + schema, "a`b") == schema);
  Need(SchemaDefinition("CREATE TABLE `t` (id int) AUTO_INCREMENT=100 DEFAULT CHARSET=utf8mb4", "t") ==
                       " (id int) DEFAULT CHARSET=utf8mb4");
  Reject([] { SchemaDefinition("CREATE TABLE `wrong` (id int)", "t"); });
  Reject([] { SchemaDefinition("CREATE TABLE `t` (v varchar(20) DEFAULT 'a\\\\b')", "t"); });
  Reject([] { SchemaDefinition("CREATE TABLE `t` (v varchar(20) DEFAULT 'unterminated)", "t"); });
}
