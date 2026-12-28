#include "cascade.h"
#include "ddl.h"
#include "table_filter.h"

#include <functional>
#include <stdexcept>
#include <string>
#include <vector>

using namespace myduck::cdc;

static void Need(bool ok, const char *what)
{
  if (!ok) throw std::runtime_error(std::string("foreign key test failed: ") + what);
}

static void Reject(const char *what, const std::function<void()> &f)
{
  try { f(); } catch (const std::runtime_error &) { return; }
  throw std::runtime_error(std::string("foreign key test expected rejection: ") + what);
}

static ForeignKey Link(const std::string &child, const std::string &column, const std::string &parent,
                       const std::string &on_delete, const std::string &on_update = "RESTRICT",
                       const std::string &type = "int(10) unsigned", const std::string &comparison = "")
{
  ForeignKey key;
  key.child = {"db", child};
  key.parent = {"db", parent};
  key.name = child + "_fk";
  key.on_delete = on_delete;
  key.on_update = on_update;
  key.columns = {column};
  key.referenced = {{"id", type, comparison, 1}};
  key.parent_columns = 2;
  return key;
}

struct Fake : Cascades::Target
{
  std::vector<std::vector<std::string>> keys;
  bool match = true;
  unsigned levels = 100;
  std::vector<std::string> statements;
  std::vector<std::vector<std::string>> times;
  std::vector<std::vector<std::string>> Read(const std::string &query, unsigned) override
  {
    if (query.find("information_schema") != std::string::npos) return times;
    if (query.find("OCTET_LENGTH") != std::string::npos) return {};
    if (query.rfind("SELECT 1 ", 0) == 0)
    {
      if (!match || !levels) return {};
      --levels;
      return {{"1"}};
    }
    return keys;
  }
  void Run(const std::string &statement) override { statements.push_back(statement); }
};

struct Deep : Fake
{
  unsigned next = 1;
  std::vector<std::vector<std::string>> Read(const std::string &query, unsigned fields) override
  {
    if (query.rfind("SELECT DISTINCT", 0) == 0) return {{std::to_string(++next)}};
    return Fake::Read(query, fields);
  }
};

static std::string Event(unsigned type, const std::string &body)
{
  std::string result(19, 0);
  result[4] = char(type);
  result += body;
  result.append(4, 0);
  for (unsigned i = 0; i < 4; ++i) result[9 + i] = char((result.size() >> (8 * i)) & 255);
  return result;
}

static std::string Map(char id, const std::string &table)
{
  std::string body(8, 0);
  body[0] = id;
  body += std::string("\2db\0", 4) + char(table.size()) + table + '\0';
  body += std::string("\2\3\3\0\0", 5);
  return Event(19, body);
}

static std::string Number(uint32_t value)
{
  std::string out;
  for (unsigned i = 0; i < 4; ++i) out += char((value >> (8 * i)) & 255);
  return out;
}

static std::string Row(unsigned type, char id, unsigned flags, const std::vector<std::pair<uint32_t, uint32_t>> &rows)
{
  std::string body(8, 0);
  body[0] = id;
  body[6] = char(flags);
  body += '\2';
  body.append(type == 24 ? 2 : 1, '\3');
  for (const auto &row : rows) body += '\0' + Number(row.first) + Number(row.second);
  return Event(type, body);
}

int main()
{
  const auto all = [](const TableKey &) { return true; };
  const auto format = Event(15, std::string(1, 1));
  Cascades items({Link("items", "order_id", "orders", "CASCADE", "CASCADE")}, false, all);
  Need(items.Size() == 1 && items.IsParent({"db", "orders"}) && !items.IsParent({"db", "items"}), "parents");

  auto changes = ParentChanges(format + Map(1, "orders") + Row(25, 1, 1, {{1, 9}, {4000000000U, 9}}), items);
  Need(changes.size() == 1 && changes[0].statements == 1 && changes[0].before.size() == 2, "delete rows");
  Fake target;
  items.Replay(changes[0], target);
  Need(target.statements == std::vector<std::string>{
      "DELETE FROM `db`.`items` WHERE `order_id` IN (1,4000000000)"}, "delete statement");

  Need(ParentChanges(format + Map(1, "orders") + Row(25, 1, 3, {{1, 9}}), items).empty(), "checks disabled");
  Need(ParentChanges(format + Map(1, "orders") + Row(24, 1, 1, {{1, 9}, {1, 10}}), items).empty(), "same key");
  Need(ParentChanges(format + Map(2, "items") + Row(25, 2, 1, {{1, 9}}), items).empty(), "child rows");
  changes = ParentChanges(format + Map(1, "orders") + Row(24, 1, 1, {{1, 9}, {2, 9}}), items);
  target = Fake();
  items.Replay(changes.at(0), target);
  Need(target.statements == std::vector<std::string>{"UPDATE `db`.`items` SET `order_id`=2 WHERE `order_id`=1"},
       "update statement");

  changes = ParentChanges(format + Map(1, "orders") + Map(2, "items") + Row(25, 1, 0, {{1, 9}}) +
                          Row(23, 2, 1, {{5, 1}}), items);
  Reject("the child is written in the same statement", [&] { Fake t; items.Replay(changes.at(0), t); });
  target = Fake();
  target.match = false;
  items.Replay(changes.at(0), target);
  Need(target.statements.empty(), "no matching children");

  TableSelection only_items("db.items", 0);
  changes = ParentChanges(format + Map(1, "orders") + Row(25, 1, 1, {{1, 9}}) + Map(2, "items") +
                          Row(25, 2, 1, {{7, 1}}), items, &only_items);
  Need(changes.size() == 1 && changes[0].statements == 0, "a parent outside the selection");

  Cascades chain({Link("lines", "invoice_id", "invoices", "CASCADE"), Link("notes", "order_id", "orders", "SET NULL"),
                  Link("invoices", "order_id", "orders", "CASCADE")}, false, all);
  changes = ParentChanges(format + Map(1, "orders") + Row(25, 1, 1, {{1, 9}}), chain);
  target = Fake();
  target.keys = {{"100"}};
  chain.Replay(changes.at(0), target);
  Need(target.statements == std::vector<std::string>{
      "UPDATE `db`.`notes` SET `order_id`=NULL WHERE (`order_id`=1)",
      "DELETE FROM `db`.`lines` WHERE (`invoice_id`=100)",
      "DELETE FROM `db`.`invoices` WHERE (`order_id`=1)"}, "chain order");

  target = Fake();
  chain.Follow(PlanDdl("ALTER TABLE notes ADD COLUMN x INT", "db", "db"));
  target.times = {{"changed`at"}};
  target.keys = {{"100"}};
  chain.Replay(changes.at(0), target);
  Need(target.statements.at(0) == "UPDATE `db`.`notes` SET `order_id`=NULL, `changed``at`=`changed``at` WHERE "
                                  "(`order_id`=1)", "automatic times are kept");

  Cascades tree({Link("tree", "parent_id", "tree", "CASCADE")}, false, all);
  changes = ParentChanges(format + Map(1, "tree") + Row(25, 1, 1, {{1, 9}}), tree);
  Deep deep;
  deep.levels = 3;
  tree.Replay(changes.at(0), deep);
  Need(deep.statements.size() == 3, "tree levels");
  Reject("a tree that is too deep", [&] { Deep t; tree.Replay(changes.at(0), t); });
  target = Fake();
  target.keys = {{"1"}, {"2"}};
  tree.Replay(changes.at(0), target);
  Need(target.statements.size() == 2, "a row that references itself");

  const auto without_invoices = [](const TableKey &table) { return table.table != "invoices"; };
  Cascades hidden({Link("lines", "invoice_id", "invoices", "CASCADE"),
                   Link("invoices", "order_id", "orders", "CASCADE")}, false, without_invoices);
  Need(hidden.Size() == 2 && hidden.Children().size() == 1, "a hidden middle table is kept");
  changes = ParentChanges(format + Map(1, "orders") + Row(25, 1, 1, {{1, 9}}), hidden);
  Reject("a hidden middle table", [&] { Fake t; hidden.Replay(changes.at(0), t); });
  Cascades partly({Link("lines", "invoice_id", "invoices", "RESTRICT", "CASCADE"),
                   Link("invoices", "order_id", "orders", "CASCADE")}, false, without_invoices);
  changes = ParentChanges(format + Map(1, "orders") + Row(25, 1, 1, {{1, 9}}), partly);
  target = Fake();
  partly.Replay(changes.at(0), target);
  Need(partly.Size() == 2 && target.statements.empty(), "a hidden table whose rows do not cascade further");
  Need(Cascades({Link("items", "order_id", "orders", "CASCADE")}, false,
                [](const TableKey &) { return false; }).Empty(), "children outside the selection");
  Need(Cascades({Link("items", "order_id", "orders", "RESTRICT")}, false, all).Empty(), "restricting keys");
  auto unreadable = Link("items", "order_id", "orders", "CASCADE");
  unreadable.parent_columns = 0;
  Reject("unreadable parent", [&] { Cascades({unreadable}, false, all); });

  auto text = Link("labels", "code", "orders", "CASCADE", "RESTRICT", "varchar(16)", "ci");
  Cascades labels({text}, false, all);
  ParentChange change;
  change.table = {"db", "orders"};
  change.columns = {0};
  change.before = {{{ParentValue::Text, "it's  "}}};
  target = Fake();
  labels.Replay(change, target);
  Need(target.statements == std::vector<std::string>{
      "DELETE FROM `db`.`labels` WHERE (RTRIM(`code`)='it''s')"}, "text key");
  Cascades compared({text}, false, all);
  compared.CheckCollations({"db", "labels"}, {{"code", "varchar(16)", "ci", 1}});
  { Fake t; change.before = {{{ParentValue::Text, "a"}}}; compared.Replay(change, t); }
  compared.CheckCollations({"db", "labels"}, {{"code", "varchar(16)", "cs", 1}});
  Reject("another collation on the target", [&] { Fake t; compared.Replay(change, t); });
  Reject("text in another charset", [&] {
    Fake t;
    Cascades({Link("labels", "code", "orders", "CASCADE", "RESTRICT", "varchar(16)", "")}, false, all).Replay(change, t);
  });
  change.before = {{{ParentValue::Text, "\xC3\xA9"}}};
  Reject("non-ASCII text", [&] { Fake t; labels.Replay(change, t); });
  Cascades dates({Link("items", "d", "orders", "CASCADE", "RESTRICT", "date")}, false, all);
  change.before = {{{ParentValue::Unsupported, "abc"}}};
  Reject("unsupported type", [&] { Fake t; dates.Replay(change, t); });
  { Fake t; t.match = false; dates.Replay(change, t); Need(t.statements.empty(), "unsupported type without children"); }
  Cascades signed_key({Link("items", "a", "orders", "CASCADE", "RESTRICT", "smallint(6)")}, false, all);
  change.before = {{{ParentValue::Integer, "\xFF\xFF"}}};
  target = Fake();
  signed_key.Replay(change, target);
  Need(target.statements.at(0) == "DELETE FROM `db`.`items` WHERE (`a`=-1)", "signed key");

  Cascades moves({Link("items", "order_id", "orders", "CASCADE", "CASCADE")}, false, all);
  const auto number = [](char value) { return std::vector<ParentValue>{{ParentValue::Integer, std::string(1, value)}}; };
  change.update = true;
  change.before = {number(1), number(3)};
  change.after = {number(2), number(4)};
  target = Fake();
  moves.Replay(change, target);
  Need(target.statements == std::vector<std::string>{
      "UPDATE `db`.`items` JOIN (VALUES (1,2),(3,4)) dt_keys(dt_old0,dt_new0) ON `db`.`items`.`order_id`=dt_keys.dt_old0 "
      "SET `db`.`items`.`order_id`=dt_keys.dt_new0"}, "keys of one event in one statement");
  change.before = {number(1), number(2)};
  change.after = {number(2), number(3)};
  target = Fake();
  moves.Replay(change, target);
  Need(target.statements == std::vector<std::string>{
      "UPDATE `db`.`items` SET `order_id`=2 WHERE `order_id`=1", "UPDATE `db`.`items` SET `order_id`=3 WHERE `order_id`=2"},
      "a key moved twice");
  change.before = {number(2), number(1)};
  change.after = {number(3), number(2)};
  target = Fake();
  target.times = {{"order_id"}};
  Cascades({Link("items", "order_id", "orders", "CASCADE", "CASCADE")}, false, all).Replay(change, target);
  Need(target.statements.size() == 2, "a child primary key moved onto another moved key");
  change.update = false;
  change.after.clear();
  change.before = {{{ParentValue::Date, "2020-01-02"}}};
  target = Fake();
  Cascades({Link("items", "d", "orders", "CASCADE", "RESTRICT", "date")}, false, all).Replay(change, target);
  Need(target.statements == std::vector<std::string>{"DELETE FROM `db`.`items` WHERE (`d`=DATE'2020-01-02')"}, "date key");

  auto dangling = Link("items", "order_id", "gone", "CASCADE");
  dangling.parent_columns = 0;
  dangling.absent = true;
  Cascades waiting({dangling}, false, all);
  auto again = Cascades::Load(waiting.Store(), false, all);
  Need(again.Size() == 1 && !again.IsParent({"db", "gone"}) && again.SelectedParents().empty(), "a key to a missing table");
  Reject("the missing parent is created", [&] { again.Follow(PlanDdl("CREATE TABLE gone (id INT PRIMARY KEY)", "db", "db")); });
  Reject("a table takes the name of the missing parent", [&] { again.Follow(PlanDdl("RENAME TABLE other TO gone", "db", "db")); });

  auto stored = Cascades::Load(chain.Store(), false, all);
  Need(stored.Store() == chain.Store() && stored.Size() == 3, "stored definition");
  Reject("damaged definition", [&] { Cascades::Load(chain.Store().substr(0, 60), false, all); });
  Need(stored.Follow(PlanDdl("RENAME TABLE invoices TO bills", "db", "db")) &&
       stored.IsParent({"db", "bills"}) && !stored.IsParent({"db", "invoices"}), "rename");
  Need(stored.Unsettled(PlanDdl("RENAME TABLE bills_new TO bills", "db", "db")) &&
       stored.Unsettled(PlanDdl("DROP TABLE lines", "db", "db")) &&
       !stored.Unsettled(PlanDdl("RENAME TABLE x TO y", "db", "db")) &&
       !stored.Unsettled(PlanDdl("ALTER TABLE lines ADD COLUMN x INT", "db", "db")), "DDL that moves the keys");
  Need(stored.Follow(PlanDdl("DROP TABLE bills", "db", "db")) && stored.Size() == 2, "drop");
  Need(!stored.Follow(PlanDdl("DROP TABLE orders", "db", "db")) && stored.Size() == 2, "drop of a parent");
  stored.Describe({"db", "orders"}, {{"extra", "int(11)", "", 1}, {"id", "bigint(20)", "", 2}, {"v", "int(11)", "", 3}});
  Need(stored.Columns({"db", "orders"}, 3)->at(0) == 1, "moved column");
  Reject("another column count", [&] { stored.Columns({"db", "orders"}, 2); });
  const auto hidden_parent = [](const TableKey &table) { return table.table != "orders"; };
  Cascades outside({Link("items", "order_id", "orders", "CASCADE")}, false, hidden_parent);
  Reject("a parent outside the selection is replaced", [&] {
    outside.Follow(PlanDdl("RENAME TABLE orders_new TO orders", "db", "db"));
  });
  Need(outside.Follow(PlanDdl("RENAME TABLE orders TO o", "db", "db")) &&
       outside.IsParent({"db", "o"}), "a parent outside the selection moves away");
  const auto plain = [&](SourceTables &tables, const std::string &query) {
    return tables.Follow(PlanDdl(query, "db", "db"));
  };
  SourceTables known("0-1-3,2-1-9", "0-1-5,2-1-9,7-1-4", {{"db", "gone"}}, false);
  Need(known.Last(0) == 5 && known.Last(3) == 0 && known.Ends(0, 5) && !known.Ends(0, 4) && known.Before(0, 6) &&
       !known.Before(2, 10) && !known.Ends(2, 9) && known.Ends(7, 4), "domains with a backlog");
  Need(known.MayHaveLaterDdl(0, 4) && known.MayHaveLaterDdl(0, 5), "another domain can still move a key");
  known.Reach(0);
  Need(known.MayHaveLaterDdl(7, 3) && !known.MayHaveLaterDdl(7, 4), "the last domain reaches the source definition");
  known.Check();
  known.Announce(7);
  known = SourceTables::Load(known.Store(), false);
  Need(known.Announced() && known.Last(7) == 4 && !known.Ends(0, 5) && known.Ends(7, 4), "stored source tables");
  auto stopped = known;
  stopped.ReachAnnounced();
  Need(!stopped.MayHaveLaterDdl(7, 5), "the initial key check survives a restart");
  Reject("a table that was not created", [&] { stopped.Check(); });
  Reject("it stays refused", [&] { SourceTables::Load(stopped.Store(), false).Check(); });
  Need(plain(known, "CREATE TABLE gone (id INT)"), "the table is created");
  known.ReachAnnounced();
  known.Check();
  Need(!known.Announced() && !plain(known, "CREATE TABLE y (id INT)"), "following ends");
  known = SourceTables(SourceTables::kUnknown, "0-1-5,2-1-9", {{"db", "gone"}}, false);
  known = SourceTables::Load(known.Store(), false);
  known.Check();
  known.Reach(0);
  Reject("a domain that may have no backlog does not delay the check", [&] { known.Check(); });
  known = SourceTables(SourceTables::kUnknown, "0-1-5,2-1-9", {}, false);
  known.Reach(0);
  known = SourceTables::Load(known.Store(), false);
  known.Check();
  known = SourceTables("", "0-1-5", {{"db", "new"}, {"db", "gone"}}, false);
  Reject("another table takes the name", [&] { auto copy = known; plain(copy, "RENAME TABLE t TO gone"); });
  Need(plain(known, "CREATE TABLE new (id INT)"), "a table created in the backlog");
  known = SourceTables::Load(known.Store(), false);
  auto late = known;
  known.Reach(0);
  Reject("a table that the target does not have", [&] { known.Check(); });
  plain(late, "CREATE TABLE t (id INT)");
  plain(late, "RENAME TABLE t TO gone");
  late.Reach(0);
  late.Check();
  known = SourceTables("0-1-5", "0-1-5", {}, false);
  Need(!plain(known, "RENAME TABLE a TO z"), "no backlog");
  known = SourceTables("", "0-1-5", {{"db", "Gone"}}, true);
  Need(known.Follow(PlanDdl("CREATE TABLE GONE (id INT)", "db", "db", {false, true})), "folded missing name");
  known.Reach(0);
  known.Check();
  Reject("a broken position", [&] { SourceTables("", "0-1", {}, false); });
  uint32_t domain = 0;
  uint64_t sequence = 0;
  Need(TransactionId(format + Event(162, std::string("\7\0\0\0\0\0\0\0\2\0\0\0\0", 13)), domain, sequence) &&
       domain == 2 && sequence == 7 && !TransactionId(format, domain, sequence), "transaction identifier");
  Cascades folded({Link("Items", "order_id", "Orders", "CASCADE")}, true, all);
  Need(folded.IsParent({"DB", "orders"}), "folded names");
}
