#include "ddl.h"
#include "skip_ddl.h"
#include "table_filter.h"

#include <iostream>
#include <stdexcept>
#include <string>
#include <vector>

using myduck::cdc::PlanDdl;
using myduck::cdc::PlanFilteredDdl;
using myduck::cdc::DdlSource;
using myduck::cdc::kNoBackslashEscapes;
using myduck::cdc::TableSelection;

namespace
{
void Check(bool value, const std::string &label)
{
  if (!value) throw std::runtime_error("test assertion failed: " + label);
}
void Good(const std::string &input, const std::string &expected, const std::string &operation,
          const std::string &table = "t", const std::string &next = "")
{
  const auto plan = PlanDdl(input, "app", "app");
  Check(plan.sql == expected, input + " -> " + plan.sql);
  Check(plan.operation == operation && plan.table == table && plan.new_table == next, input + " names");
  Check(plan.database == "app" && plan.new_database == (next.empty() ? "" : "app") &&
        plan.selected, "legacy qualified metadata: " + input);
}
void Bad(const std::string &input, const std::string &context = "app", const std::string &allowed = "app")
{
  bool failed = false;
  try { PlanDdl(input, context, allowed); }
  catch (const std::runtime_error &) { failed = true; }
  Check(failed, "accepted: " + input);
}
void Supported()
{
  Good("create table if not exists app.t (id int(11) unsigned not null auto_increment, "
       "k int(11) not null default '0', c char(120) not null default '', "
       "pad char(60) not null default '', primary key (id), key k_1 (k)) "
       "engine=InnoDB default charset=utf8mb4 collate utf8mb4_general_ci",
       "CREATE TABLE IF NOT EXISTS `app`.`t` (`id` INT(11) UNSIGNED NOT NULL AUTO_INCREMENT, "
       "`k` INT(11) NOT NULL DEFAULT '0', `c` CHAR(120) NOT NULL DEFAULT '', "
       "`pad` CHAR(60) NOT NULL DEFAULT '', PRIMARY KEY (`id`), KEY `k_1` (`k`)) "
       "ENGINE=DuckDB DEFAULT CHARSET=utf8mb4 COLLATE=`utf8mb4_general_ci`", "CREATE");
  Good("CREATE TABLE t (id BIGINT PRIMARY KEY, a decimal(20,5) default -12.50, "
       "b datetime(6) default NULL, c varchar(64) null, d blob, index ix (c,id)) ENGINE=DuckDB",
       "CREATE TABLE `app`.`t` (`id` BIGINT PRIMARY KEY, `a` DECIMAL(20,5) DEFAULT -12.50, "
       "`b` DATETIME(6) DEFAULT NULL, `c` VARCHAR(64) NULL, `d` BLOB, KEY `ix` (`c`, `id`)) ENGINE=DuckDB",
       "CREATE");
  Good("DROP TABLE IF EXISTS app.t", "DROP TABLE IF EXISTS `app`.`t`", "DROP");
  Good("RENAME TABLE t TO app.next", "RENAME TABLE `app`.`t` TO `app`.`next`", "RENAME", "t", "next");
  Good("truncate t", "TRUNCATE TABLE `app`.`t`", "TRUNCATE");
  Good("TRUNCATE TABLE app.t", "TRUNCATE TABLE `app`.`t`", "TRUNCATE");
  Good("alter table t add x integer null", "ALTER TABLE `app`.`t` ADD COLUMN `x` INTEGER NULL", "ALTER");
  Good("ALTER TABLE t ADD COLUMN x VARCHAR(12) NOT NULL DEFAULT 'it''s'",
       "ALTER TABLE `app`.`t` ADD COLUMN `x` VARCHAR(12) NOT NULL DEFAULT 'it''s'", "ALTER");
  Good("ALTER TABLE t DROP x", "ALTER TABLE `app`.`t` DROP COLUMN `x`", "ALTER");
  Good("ALTER TABLE t DROP COLUMN `PRIMARY`", "ALTER TABLE `app`.`t` DROP COLUMN `PRIMARY`", "ALTER");
  for (const auto &query : {"DROP TABLE t -- x", "DROP TABLE t --", "DROP TABLE t # x", "DROP /*x*/ TABLE t",
                            "/* \xc3\xa9 */ DROP TABLE/**/t", "-- x\nDROP TABLE t", "# x ' ` \nDROP TABLE t",
                            "DROP TABLE t /* , u */", "DROP -- /*\nTABLE t", "DROP TABLE t /*+ x *//* y */"})
    Good(query, "DROP TABLE `app`.`t`", "DROP");
  Good("CREATE TABLE `t``x` (`c``d` TEXT DEFAULT 'x''); DROP TABLE app.t; --')",
       "CREATE TABLE `app`.`t``x` (`c``d` TEXT DEFAULT 'x''); DROP TABLE app.t; --') ENGINE=DuckDB",
       "CREATE", "t`x");
  Good("CREATE TABLE t (x TEXT DEFAULT '/* harmless */ # -- ;', y BOOL DEFAULT TRUE, z INT DEFAULT +02)",
       "CREATE TABLE `app`.`t` (`x` TEXT DEFAULT '/* harmless */ # -- ;', `y` BOOL DEFAULT TRUE, "
       "`z` INT DEFAULT 02) ENGINE=DuckDB", "CREATE");
  Check(PlanDdl("DROP TABLE app.t", "other", "app").sql == "DROP TABLE `app`.`t`", "qualified context");
  Check(PlanDdl("DROP TABLE app.t", "", "app").table == "t", "empty qualified context");
  Check(PlanDdl("DROP TABLE `a``b`.`t``b`", "a`b", "a`b").sql ==
        "DROP TABLE `a``b`.`t``b`", "database escaping");
  const std::vector<std::string> types = {
      "TINYINT(1)", "SMALLINT", "MEDIUMINT UNSIGNED", "INT", "INTEGER", "BIGINT", "FLOAT", "DOUBLE",
      "DECIMAL", "NUMERIC(65,30)", "BOOL", "BOOLEAN", "DATE", "YEAR", "DATETIME",
      "TIME(6)", "CHAR", "CHAR(255)", "VARCHAR(65535)", "BINARY(255)", "VARBINARY(65535)",
      "TINYBLOB", "BLOB", "MEDIUMBLOB", "LONGBLOB", "TINYTEXT", "TEXT", "MEDIUMTEXT", "LONGTEXT"};
  for (const auto &type : types)
    Check(!PlanDdl("CREATE TABLE t (x " + type + ")", "app", "app").sql.empty(), type);
}
void Names()
{
  bool utf8 = true;
  const std::string name = "\xd0\x98\xd0\xbc\xd1\x8f";
  const auto good = [&](const std::string &query, const std::string &expected) {
    const DdlSource source{utf8};
    const auto plan = PlanDdl(query, "app", "app", source);
    Check(plan.sql == expected, query + " -> " + plan.sql);
    Check(PlanDdl(plan.sql, "app", "app", source).sql == plan.sql, "canonical: " + query);
  };
  good("ALTER TABLE t ADD `a#b.c/d` INT", "ALTER TABLE `app`.`t` ADD COLUMN `a#b.c/d` INT");
  good("ALTER TABLE t ADD COLUMN `" + name + "` INT", "ALTER TABLE `app`.`t` ADD COLUMN `" + name + "` INT");
  good("ALTER TABLE t ADD " + name + " INT", "ALTER TABLE `app`.`t` ADD COLUMN `" + name + "` INT");
  good("ALTER TABLE t DROP COLUMN `#`", "ALTER TABLE `app`.`t` DROP COLUMN `#`");
  good("CREATE TABLE t (`№` INT, `x.y` INT, PRIMARY KEY(`№`), KEY `k." + name + "` (`x.y`))",
       "CREATE TABLE `app`.`t` (`№` INT, `x.y` INT, PRIMARY KEY (`№`), KEY `k." + name + "` (`x.y`)) ENGINE=DuckDB");
  good("CREATE TABLE t (`" + name + "` INT, PRIMARY KEY(`\xd0\xb8\xd0\xbc\xd1\x8f`))",
       "CREATE TABLE `app`.`t` (`" + name + "` INT, PRIMARY KEY (`\xd0\xb8\xd0\xbc\xd1\x8f`)) ENGINE=DuckDB");
  std::string longest;
  for (unsigned i = 0; i < 64; ++i) longest += "\xd1\x8f";
  good("ALTER TABLE t DROP `" + longest + "`", "ALTER TABLE `app`.`t` DROP COLUMN `" + longest + "`");
  const auto bad = [&](const std::string &query, const std::string &reason, bool client = true) {
    utf8 = client;
    try { PlanDdl(query, "app", "app", DdlSource{utf8}); }
    catch (const std::runtime_error &error)
    {
      utf8 = true;
      Check(std::string(error.what()).find(reason) != std::string::npos, query + " -> " + error.what());
      return;
    }
    throw std::runtime_error("accepted: " + query);
  };
  bad("ALTER TABLE t ADD `" + name + "` INT", "did not use UTF-8", false);
  bad("ALTER TABLE t ADD " + name + " INT", "did not use UTF-8", false);
  bad("ALTER TABLE t ADD `a\\b` INT", "`a\\b` has a control character or a backslash");
  bad("ALTER TABLE t ADD `a\nb` INT", "the name has a control character");
  bad("ALTER TABLE t ADD `#mdb_row_no` INT", "reserved");
  bad("DROP TABLE `" + name + "`", "`" + name + "` of a table");
  bad("DROP TABLE `a#b`", "`a#b` of a table");
  for (const auto &broken : {"\xd0", "\xff", "\xc0\xaf", "\xed\xa0\x80", "\xe0\x80\x80", "\xf0\x9f\x98\x80"})
    bad("ALTER TABLE t ADD `x" + std::string(broken) + "` INT", "unsupported CDC DDL");
  bad("ALTER TABLE t DROP `" + longest + "a`", "unsupported CDC DDL");
}
void Rejected()
{
  const std::vector<std::string> cases = {
      "",
      " ",
      ";",
      "DROP TABLE t; DROP DATABASE app",
      "DROP TABLE t--x",
      "DROP /*x TABLE t",
      "/* x */",
      "DROP TABLE t /*/",
      "DROP TABLE t /* x */ */",
      "DROP TABLE t / * x */",
      "-- DROP TABLE t",
      "DROP TABLE t\nSELECT 1",
      "DROP TEMPORARY TABLE t",
      "TRUNCATE TABLE t CASCADE",
      "RENAME TABLE t TO other.u",
      "RENAME TABLE other.t TO u",
      "DROP TABLE app.t.x",
      "DROP TABLE `app.t`",
      "DROP TABLE `../t`",
      "DROP TABLE `t `",
      "DROP TABLE ``",
      "DROP TABLE `#mysql50#t`",
      "DROP TABLE \"t\"",
      "DROP TABLE `unterminated",
      "DROP TABLE `t\\`",
      "DROP TABLE t\xc3\xa9",
      "CREATE TEMPORARY TABLE t (x INT)",
      "CREATE TABLE t AS SELECT 1",
      "CREATE TABLE t (x INT) AS SELECT 1",
      "CREATE TABLE t ()",
      "CREATE TABLE t (x INT,)",
      "CREATE TABLE t (x INT) PARTITION BY HASH(x) PARTITIONS 2",
      "CREATE TABLE t (x INT) ENGINE=MyISAM",
      "CREATE TABLE t (x INT) DATA DIRECTORY='/tmp'",
      "CREATE TABLE t (x INT) TABLESPACE ts",
      "CREATE TABLE t (x INT) DEFAULT CHARSET=latin1",
      "CREATE TABLE t (x INT) COLLATE=foo()",
      "CREATE TABLE t (x TEXT CHARACTER SET latin1)",
      "CREATE TABLE t (x TEXT COLLATE latin1_bin)",
      "CREATE TABLE t (x INT, FOREIGN KEY(x) REFERENCES u(x) ON DELETE CASCADE)",
      "CREATE TABLE t (x INT REFERENCES u(x) ON UPDATE SET NULL)",
      "CREATE TABLE t (x INT GENERATED ALWAYS AS (1))",
      "CREATE TABLE t (x INT AS (1))",
      "CREATE TABLE t (x INT INVISIBLE)",
      "CREATE TABLE t (x INT DEFAULT (1))",
      "CREATE TABLE t (x INT DEFAULT (SELECT 1))",
      "CREATE TABLE t (x TEXT DEFAULT load_file('/tmp/x'))",
      "CREATE TABLE t (x INT DEFAULT rand())",
      "CREATE TABLE t (x INT DEFAULT abs(1))",
      "CREATE TABLE t (x INT DEFAULT 1+1)",
      "CREATE TABLE t (x TEXT DEFAULT 'unterminated)",
      "CREATE TABLE t (x INT AUTO_INCREMENT)",
      "CREATE TABLE t (x GEOMETRY)",
      "CREATE TABLE t (x INET4)",
      "CREATE TABLE t (x INET6)",
      "CREATE TABLE t (x VARCHAR)",
      "CREATE TABLE t (x INT) UNION=(other.t)",
      "CREATE TABLE t (x INT) WITH SYSTEM VERSIONING",
      "ALTER TABLE t ADD x INT PRIMARY KEY",
      "ALTER TABLE t ADD x INT AUTO_INCREMENT",
      "ALTER TABLE t ADD x UUID DEFAULT UUID()",
      "ALTER TABLE t ADD x INT DEFAULT (NEXTVAL(s))",
      "ALTER TABLE t ADD FOREIGN KEY(x) REFERENCES u(x) ON DELETE SET NULL",
      "ALTER TABLE t ADD PARTITION PARTITIONS 1",
      "ALTER TABLE t DROP PARTITION p",
      "ALTER TABLE t TRUNCATE PARTITION p",
      "ALTER TABLE t COALESCE PARTITION 1",
      "ALTER TABLE t REORGANIZE PARTITION p INTO (PARTITION q VALUES LESS THAN (1))",
      "ALTER TABLE t EXCHANGE PARTITION p WITH TABLE u",
      "ALTER TABLE t REMOVE PARTITIONING",
      "ALTER TABLE t PARTITION BY HASH(x)",
      "ALTER TABLE t ADD SYSTEM VERSIONING",
      "ALTER TABLE t DISCARD TABLESPACE",
      "ALTER IGNORE TABLE t ADD UNIQUE (x)",
      "ALTER TABLE t ENGINE=MyISAM",
      "ALTER TABLE t CONVERT TO CHARACTER SET latin1",
      "ALTER TABLE t DEFAULT CHARSET=latin1",
      "ALTER TABLE t MODIFY x INT, DROP PARTITION p",
      "ALTER TABLE t ADD KEY(x), TRUNCATE PARTITION p",
      "SET STATEMENT max_statement_time=1 FOR TRUNCATE t",
      "CREATE PROCEDURE p() SELECT 1",
      "CALL p()",
      "SELECT load_file('/tmp/x')",
      "USE app",
      "GRANT ALL ON app.* TO x",
      "SET GLOBAL local_infile=1",
      "INSTALL SONAME 'x'"};
  for (const auto &input : cases) Bad(input);
  for (const auto &db : {"mysql", "MYSQL", "information_schema", "performance_schema", "sys"})
    Check(!PlanDdl("DROP TABLE t", db, db).selected, std::string("system database ") + db);
  Check(!PlanDdl("DROP TABLE t", "other", "app").selected && !PlanDdl("DROP TABLE t", "APP", "app").selected, "other database");
  Check(!PlanDdl("ALTER TABLE other.t DROP PARTITION p", "app", "app").selected, "unsupported DDL outside the list");
  Bad("DROP TABLE t" + std::string(1, '\0'));
  Bad("CREATE TABLE t (x TEXT DEFAULT 'a" + std::string(1, '\0') + "b')");
  Bad("DROP TABLE `" + std::string(65, 'x') + "`");
  Bad(std::string(1024 * 1024 + 1, ' '));
  std::string tokens;
  for (unsigned n = 0; n < 33000; ++n) tokens += "x ";
  Bad(tokens);
}
void FilteredBad(const std::string &query, const TableSelection &selection,
                 const std::string &context = "app", const std::string &message = "")
{
  try { PlanFilteredDdl(query, context, selection); }
  catch (const std::runtime_error &error)
  {
    Check(std::string(error.what()).find(message) != std::string::npos, query + ": " + error.what());
    return;
  }
  Check(false, "filtered accepted: " + query);
}
void Filtered()
{
  const TableSelection selection("app.t,app.next,other.t,whole.*", 0);
  const std::vector<std::string> statements = {
      "CREATE TABLE % (id INT PRIMARY KEY, x VARCHAR(12) DEFAULT 'it''s') ENGINE=InnoDB",
      "DROP TABLE IF EXISTS %", "TRUNCATE %", "ALTER TABLE % ADD x INT NULL",
      "ALTER TABLE % DROP x", "RENAME TABLE % TO app.next"};
  for (bool selected : {false, true})
    for (const auto &statement : statements)
    {
      auto query = statement;
      query.replace(query.find('%'), 1, selected ? "app.t" : "excluded.t");
      if (!selected && query.find("RENAME") == 0)
        query.replace(query.find("app.next"), 8, "elsewhere.next");
      const auto plan = PlanFilteredDdl(query, "unrelated", selection);
      Check(plan.selected == selected && plan.table == "t" &&
            plan.database == (selected ? "app" : "excluded"), query);
      if (!selected) continue;
      Check(plan.sql.find("`app`.`t`") != std::string::npos, "qualified SQL: " + query);
      if (plan.operation == "CREATE")
        Check(plan.sql.find("ENGINE=DuckDB") != std::string::npos, "filtered engine");
      const auto again = PlanFilteredDdl(plan.sql, "", selection);
      Check(again.sql == plan.sql && again.operation == plan.operation &&
            again.database == plan.database && again.table == plan.table &&
            again.new_database == plan.new_database && again.new_table == plan.new_table &&
            again.selected == plan.selected, "filtered canonical roundtrip: " + query);
    }
  Check(PlanFilteredDdl("DROP TABLE app.t", "sys", selection).selected, "irrelevant system context");
  Check(PlanFilteredDdl("DROP TABLE app.t", "../bad", selection).selected, "irrelevant invalid context");
  Check(PlanFilteredDdl("DROP TABLE app.t", "", selection).selected, "no qualified context");
  Check(PlanFilteredDdl("DROP TABLE t", "app", selection).selected, "unqualified selected context");
  Check(!PlanFilteredDdl("DROP TABLE t", "excluded", selection).selected, "unqualified excluded context");
  Check(PlanFilteredDdl("DROP TABLE other.t", "app", selection).selected, "second database same name");
  Check(!PlanFilteredDdl("DROP TABLE third.t", "app", selection).selected, "third database same name");
  Check(PlanFilteredDdl("DROP TABLE whole.anything", "", selection).selected, "schema wildcard");
  FilteredBad("DROP TABLE t", selection, "");
  Check(!PlanFilteredDdl("DROP TABLE t", "sys", selection).selected, "unqualified system context");
  FilteredBad("RENAME TABLE app.t TO excluded.next", selection, "", "crosses table selection boundary");
  FilteredBad("RENAME TABLE excluded.t TO app.next", selection, "", "crosses table selection boundary");
  FilteredBad("RENAME TABLE app.t TO other.t", selection, "", "cross-schema");
  FilteredBad("RENAME TABLE app.t TO APP.next", TableSelection("app.t,APP.next", 0), "", "cross-schema");
  for (unsigned mode : {0u, 1u, 2u})
  {
    const TableSelection mixed("App.T,App.Next", mode);
    Check(PlanFilteredDdl("DROP TABLE App.T", "", mixed).selected, "exact mixed case");
    Check(PlanFilteredDdl("DROP TABLE app.t", "", mixed).selected == (mode != 0), "case classification");
    Check(PlanFilteredDdl("DROP TABLE t", "APP", mixed).selected == (mode != 0), "case context");
    if (mode)
    {
      const auto rename = PlanFilteredDdl("RENAME TABLE APP.t TO app.NEXT", "", mixed);
      Check(rename.selected && rename.database == "APP" && rename.new_database == "app" &&
            rename.new_table == "NEXT", "folded same schema rename");
    }
  }
  const std::vector<std::string> unsupported = {
      "UPDATE excluded.t SET x=1", "ALTER TABLE excluded.t EXCHANGE PARTITION p WITH TABLE app.t",
      "ALTER TABLE excluded.t RENAME TO app.t", "ALTER TABLE excluded.t ADD x INT, RENAME app.next", "CALL p()",
      "RENAME TABLE excluded.t TO elsewhere.t, excluded.t TO app.next", "DROP TABLE excluded.t.x"};
  for (const auto &query : unsupported) FilteredBad(query, selection);
  for (const auto &query : {"CREATE TABLE excluded.t AS SELECT 1", "CREATE TABLE excluded.t (x GEOMETRY)",
                            "ALTER TABLE excluded.t DROP PARTITION p", "ALTER TABLE excluded.t RENAME TO elsewhere.t",
                            "ALTER TABLE excluded.t RENAME COLUMN a TO b", "DROP TABLE mysql.user", "DROP TABLE sys.t"})
    Check(!PlanFilteredDdl(query, "app", selection).selected, std::string("skipped: ") + query);
  for (const auto &query : {"CREATE TABLE excluded.`a.b` (x INT)", "CREATE TABLE excluded.t (x TEXT DEFAULT 'a\\0')",
                            "SET STATEMENT max_statement_time=1 FOR ALTER TABLE excluded.t ADD x INT", "CREATE SEQUENCE excluded.s",
                            "ALTER IGNORE TABLE excluded.t ADD UNIQUE (x)", "CREATE OR REPLACE SEQUENCE excluded.s START 2"})
    Check(!PlanFilteredDdl(query, "app", selection).selected, std::string("skipped: ") + query);
  for (const auto &query : {"CREATE DATABASE excluded", "DROP DATABASE IF EXISTS excluded"})
    Check(PlanFilteredDdl(query, "app", selection).nothing, std::string("database outside the list: ") + query);
  const auto made = PlanDdl("CREATE DATABASE IF NOT EXISTS app CHARACTER SET utf8mb4", "app", "app");
  Check(made.selected && made.sql == "CREATE DATABASE IF NOT EXISTS `app`", "create database: " + made.sql);
  const auto dropped = PlanDdl("DROP DATABASE app", "app", "app");
  Check(dropped.selected && dropped.operation == "DROP DATABASE", "drop database");
  const auto mixed = PlanFilteredDdl("DROP TABLE excluded.t, app.t", "app", selection);
  Check(mixed.selected && mixed.sql == "DROP TABLE `app`.`t`", "a list with excluded tables: " + mixed.sql);
}
void Changes()
{
  Good("ALTER TABLE IF EXISTS t ADD IF NOT EXISTS a INT, DROP IF EXISTS b",
       "ALTER TABLE IF EXISTS `app`.`t` ADD COLUMN IF NOT EXISTS `a` INT, DROP COLUMN IF EXISTS `b`, ALGORITHM=COPY", "ALTER");
  Good("ALTER TABLE t ADD a INT, ORDER BY x, y DESC", "ALTER TABLE `app`.`t` ADD COLUMN `a` INT", "ALTER");
  Good("ALTER TABLE t ADD a VARCHAR(5) CHARACTER SET utf8 COLLATE utf8_bin",
       "ALTER TABLE `app`.`t` ADD COLUMN `a` VARCHAR(5) CHARACTER SET utf8 COLLATE `utf8_bin`", "ALTER");
  Check(PlanDdl("ALTER TABLE t ADD a INT, DROP b", "app", "app").in_place, "in place: add and drop");
  const auto stamp = PlanDdl("ALTER TABLE t ADD a TIMESTAMP NULL DEFAULT '2024-01-01'", "app", "app");
  Check(!stamp.in_place && stamp.sql.find("ALGORITHM=COPY") != std::string::npos, "a TIMESTAMP default needs a copy");
  for (const auto &query : {"ALTER TABLE t ADD a INT FIRST", "ALTER TABLE t MODIFY a INT", "ALTER TABLE t ADD a DATETIME DEFAULT NOW()",
                            "ALTER TABLE t ADD a TIMESTAMP NOT NULL", "ALTER TABLE t RENAME COLUMN a TO b"})
    Check(!PlanDdl(query, "app", "app").in_place, std::string("needs a rebuild: ") + query);
  Good("ALTER TABLE t ADD a INT NOT NULL DEFAULT 1 AFTER id, DROP b, MODIFY c BIGINT, CHANGE d e INT FIRST",
       "ALTER TABLE `app`.`t` ADD COLUMN `a` INT NOT NULL DEFAULT 1 AFTER `id`, DROP COLUMN `b`, MODIFY COLUMN `c` BIGINT, "
       "CHANGE COLUMN `d` `e` INT FIRST, ALGORITHM=COPY", "ALTER");
  Good("ALTER TABLE t ADD (a INT, b INT), ADD KEY k(a), ADD UNIQUE(b), ALGORITHM=INPLACE, LOCK=NONE",
       "ALTER TABLE `app`.`t` ADD COLUMN `a` INT, ADD COLUMN `b` INT, ALGORITHM=COPY", "ALTER");
  Good("ALTER TABLE t ADD a DATETIME DEFAULT now(3)",
       "ALTER TABLE `app`.`t` ADD COLUMN `a` DATETIME DEFAULT CURRENT_TIMESTAMP(3), ALGORITHM=COPY", "ALTER");
  Good("ALTER TABLE t DROP INDEX `PRIMARY`, ADD PRIMARY KEY (a)",
       "ALTER TABLE `app`.`t` DROP PRIMARY KEY, ADD PRIMARY KEY (`a`), ALGORITHM=COPY", "ALTER");
  Good("ALTER TABLE t ADD x INT, RENAME TO u", "ALTER TABLE `app`.`t` ADD COLUMN `x` INT, ALGORITHM=COPY, RENAME TO `app`.`u`",
       "ALTER", "t", "u");
  Check(PlanDdl("ALTER TABLE t ADD KEY(x), COMMENT 'c'", "app", "app").sql ==
        "ALTER TABLE `app`.`t` COMMENT='c'", "a comment with an index");
  Check(PlanDdl("ALTER TABLE t ADD CONSTRAINT f FOREIGN KEY (x) REFERENCES u(x)", "app", "app").nothing, "a key without cascades");
  Check(PlanDdl("CREATE TABLE t (id INT PRIMARY KEY)", "app", "app").needs_database_collation, "collation of the database");
  Check(PlanDdl("CREATE TABLE t (id INT PRIMARY KEY) CHARSET=utf8mb4", "app", "app").needs_utf8mb4_collation,
        "collation of utf8mb4");
  Check(PlanDdl("CREATE TABLE t (id INT PRIMARY KEY)", "app", "app", {false, false, kNoBackslashEscapes, "utf8mb4_bin"}).sql ==
        "CREATE TABLE `app`.`t` (`id` INT PRIMARY KEY) ENGINE=DuckDB COLLATE=`utf8mb4_bin`", "collation of the source");
  Check(PlanDdl("DROP TABLE t", "APP", "app", {false, true}).selected, "folded names");
  try { PlanDdl("ALTER TABLE t DROP PARTITION p", "app", "app"); }
  catch (const std::runtime_error &error)
  {
    Check(std::string(error.what()).find("of app.t: partition changes") != std::string::npos, error.what());
    return;
  }
  Check(false, "a partition change");
}
void Boundaries()
{
  const std::string valid = "CREATE TABLE `t``x` (id INT PRIMARY KEY, x VARCHAR(30) DEFAULT 'a''b') ENGINE=InnoDB";
  for (size_t n = 0; n < valid.size(); ++n)
  {
    try { PlanDdl(valid.substr(0, n), "app", "app"); }
    catch (const std::runtime_error &) {}
  }
  for (unsigned byte = 0; byte < 256; ++byte)
  {
    const std::string insertion(1, static_cast<char>(byte));
    if (byte == 0 || byte > 127)
      Bad("CREATE TABLE t (x TEXT DEFAULT 'a" + insertion + "b')");
    for (size_t pos = 0; pos <= valid.size(); ++pos)
    {
      std::string mutated = valid;
      mutated.insert(pos, insertion);
      std::string canonical;
      try { canonical = PlanDdl(mutated, "app", "app").sql; }
      catch (const std::runtime_error &) { continue; }
      Check(PlanDdl(canonical, "app", "app").sql == canonical, "unstable canonical SQL");
    }
  }
}
void Skipped()
{
  const auto skip = [](const std::string &query, const std::string &what, bool queries = false,
                       uint64_t sql_mode = 0) {
    const auto found = myduck::cdc::SkipDdl(query, "app", false, sql_mode);
    Check(found.has_value(), "not skipped: " + query);
    Check(found->what == what && found->changes_queries == queries,
          query + " -> " + found->what);
  };
  const std::string options = " (only indexes or options)";
  skip("GRANT SELECT ON *.* TO 'u'@'%' IDENTIFIED BY 'secret'", "GRANT");
  skip("/* \xc3\xa9 */ REVOKE ALL PRIVILEGES, GRANT OPTION FROM u", "REVOKE");
  skip("CREATE USER 'u'@'%' IDENTIFIED BY 'secret'", "CREATE USER");
  skip("CREATE OR REPLACE ROLE r", "CREATE ROLE");
  skip("ALTER USER u ACCOUNT LOCK", "ALTER USER");
  skip("DROP USER IF EXISTS u", "DROP USER");
  skip("RENAME USER a TO b", "RENAME USER");
  skip("SET PASSWORD FOR u = 'secret'", "SET PASSWORD or SET DEFAULT ROLE");
  skip("set default role r for u", "SET PASSWORD or SET DEFAULT ROLE");
  skip("FLUSH TABLES", "FLUSH");
  skip("ANALYZE TABLE t PERSISTENT FOR ALL", "ANALYZE TABLE");
  skip("optimize table a, b", "OPTIMIZE TABLE");
  skip("CREATE VIEW v AS SELECT * FROM t WHERE x > 1", "CREATE VIEW app.v", true);
  skip("CREATE OR REPLACE ALGORITHM=MERGE DEFINER=`a``b`@`%` SQL SECURITY INVOKER VIEW app.v (`\xc3\xa9`) AS SELECT 1",
       "CREATE VIEW app.v", true);
  skip("/*!50001 CREATE ALGORITHM=UNDEFINED */ /*!50013 DEFINER=root@localhost SQL SECURITY DEFINER */ "
       "/*!50001 VIEW `v` AS select 1 */", "CREATE VIEW app.v", true);
  skip("ALTER VIEW v AS SELECT 1", "ALTER VIEW app.v", true);
  skip("DROP VIEW IF EXISTS v, other.w", "DROP VIEW app.v, other.w", true);
  skip("CREATE DEFINER=root@my-host.example TRIGGER tr AFTER INSERT ON t FOR EACH ROW DELETE FROM u", "CREATE TRIGGER app.tr");
  skip("CREATE DEFINER=CURRENT_USER() PROCEDURE p() DROP TABLE t", "CREATE PROCEDURE app.p", true);
  skip("CREATE OR REPLACE AGGREGATE FUNCTION f(x INT) RETURNS INT RETURN 1", "CREATE FUNCTION app.f", true);
  skip("CREATE PACKAGE BODY app.pb AS END", "CREATE PACKAGE BODY app.pb", true);
  skip("ALTER EVENT e DISABLE", "ALTER EVENT app.e");
  skip("DROP TRIGGER app.tr", "DROP TRIGGER app.tr");
  skip("CREATE INDEX i USING BTREE ON t (a(5), b DESC) COMMENT 'x'", "CREATE INDEX i ON app.t");
  skip("CREATE UNIQUE INDEX IF NOT EXISTS i ON app.t (a)", "CREATE INDEX i ON app.t");
  skip("CREATE OR REPLACE UNIQUE INDEX i ON t (a)", "CREATE INDEX i ON app.t");
  skip("DROP INDEX `i x` ON t", "DROP INDEX i x ON app.t");
  skip("ALTER TABLE t ADD INDEX (a, b(3)) COMMENT 'a, b', ADD UNIQUE KEY u (c), ADD FULLTEXT f (d), "
       "ADD CONSTRAINT c UNIQUE (e), ADD CONSTRAINT UNIQUE (g) USING HASH KEY_BLOCK_SIZE=4 NOT IGNORED, "
       "ADD INDEX IF NOT EXISTS z USING BTREE (a DESC), ADD FULLTEXT KEY y (d) WITH PARSER n, ADD VECTOR INDEX (e) M=8 DISTANCE=cosine, DROP INDEX i, DROP KEY IF EXISTS `k`",
       "ALTER TABLE app.t" + options);
  skip("ALTER ONLINE TABLE IF EXISTS app.t WAIT 5 RENAME INDEX a TO b, ALTER INDEX b NOT IGNORED, ALGORITHM=INPLACE, "
       "LOCK=NONE", "ALTER TABLE app.t" + options);
  skip("ALTER TABLE t COMMENT='x' AUTO_INCREMENT=5, ENGINE = InnoDB, FORCE, DISABLE KEYS", "ALTER TABLE app.t" + options);
  skip("CREATE USER 'DOM\\\\bob'@'%'", "CREATE USER");
  skip("CREATE USER 'a\xff\nb'@'%'", "CREATE USER");
  skip("ALTER TABLE t COMMENT='a\\'b \\\\'", "ALTER TABLE app.t" + options);
  skip("ALTER TABLE t COMMENT='a\\'", "ALTER TABLE app.t" + options, false, 1ULL << 20);
  skip("ALTER TABLE t ADD INDEX (a) COMMENT \"a\\\"", "ALTER TABLE app.t" + options, false, 4);
  Check(!myduck::cdc::SkipDdl("ALTER TABLE t COMMENT='a\\'", "app"), "an unfinished string is skipped");
  Check(!myduck::cdc::SkipDdl("ALTER TABLE t COMMENT='\xbf\\'', ADD x INT", "app"), "a multibyte client is skipped");
  for (const std::string query : {"DROP INDEX `a\\b` ON t", "CREATE VIEW `a\\b` AS SELECT 1"})
    Check(!myduck::cdc::SkipDdl(query, "app"), "skipped: " + query);
  const std::string name = "\xd0\xb8\xd0\xbc\xd1\x8f";
  for (const std::string query : {"ALTER TABLE t ADD INDEX `" + name + "` (`" + name + "`) COMMENT '" + name + "'",
                                  "ALTER TABLE t ADD UNIQUE " + name + " (" + name + "), DROP KEY `" + name + "`",
                                  "CREATE INDEX " + name + " ON t (a)", "DROP VIEW `" + name + "`"})
  {
    Check(!myduck::cdc::SkipDdl(query, "app"), "skipped without UTF-8: " + query);
    Check(myduck::cdc::SkipDdl(query, "app", true).has_value(), "not skipped: " + query);
  }
  for (const std::string query : {"ALTER TABLE t ADD " + name + " INT", "ALTER TABLE t ADD INDEX (" + name + "), DROP " + name,
                                  "ALTER TABLE t ADD INDEX (" + name + ") " + name, "CREATE TABLE " + name + " (a INT)"})
    Check(!myduck::cdc::SkipDdl(query, "app", true), "skipped: " + query);
  for (const auto &query : {
           "", "CREATE", "CREATE TABLE view (x INT)", "CREATE TABLE t AS SELECT 1", "CREATE OR REPLACE TABLE t (x INT)",
           "DROP TABLE t", "DROP TABLE view", "TRUNCATE TABLE t", "RENAME TABLE user TO u", "CREATE DATABASE d",
           "DROP DATABASE d", "ALTER DATABASE d CHARACTER SET latin1", "CREATE SEQUENCE s", "SET x = 1",
           "REPAIR TABLE t", "ANALYZE DELETE FROM t", "INSERT INTO t VALUES (1)", "DELETE FROM t", "CALL p()",
           "CREATE UNIQUE VIEW v AS SELECT 1", "CREATE UNIQUE TABLE t (x INT)", "ALTER INDEX i ON t",
           "DROP INDEX `PRIMARY` ON t", "DROP INDEX i", "/*! CREATE */ VIEW v AS SELECT 1",
           "/*!100000 CREATE */ VIEW v AS SELECT 1", "/*!50700 CREATE */ VIEW v AS SELECT 1", "/* CREATE VIEW v AS SELECT 1",
           "/*!!50001 CREATE */ VIEW v AS SELECT 1", "/*M!100001 CREATE */ VIEW v AS SELECT 1",
           "ALTER TABLE t", "ALTER TABLE t ADD COLUMN x INT", "ALTER TABLE t ADD x INT", "ALTER TABLE t ADD `key` INT",
           "ALTER TABLE t ADD INDEX i (a), ADD x INT", "ALTER TABLE t ADD INDEX i (a), DROP x",
           "ALTER TABLE t ADD PRIMARY KEY (a)", "ALTER TABLE t DROP PRIMARY KEY", "ALTER TABLE t DROP KEY `primary`",
           "ALTER TABLE t ADD CONSTRAINT c FOREIGN KEY (a) REFERENCES u (a)", "ALTER TABLE t DROP CONSTRAINT c",
           "ALTER TABLE t ADD CONSTRAINT c PRIMARY KEY (a)", "ALTER TABLE t DROP FOREIGN KEY c",
           "ALTER TABLE t ADD vector INT", "ALTER TABLE t ADD vector INT(11)", "ALTER TABLE t ADD vector VARCHAR(10) DEFAULT 'a'",
           "ALTER TABLE t ADD INDEX i (a), ADD vector INT AFTER id", "ALTER TABLE t ADD INDEX i (a) AFTER b",
           "ALTER TABLE t ADD INDEX i (a /*M!999999 ( */ ), DROP COLUMN b /*M!999999 ) */", "CREATE VIEW `a\nb` AS SELECT 1",
           "ALTER TABLE t ADD INDEX i (a) PARTITION BY HASH (a)",
           "ALTER TABLE t ADD INDEX i (`a\nb`)", "ALTER TABLE t ADD INDEX i (`a\\b`)", "CREATE USER `\xbf`@'%'", "ALTER TABLE t REMOVE PARTITIONING",
           "ALTER TABLE t ADD INDEX i (a", "ALTER TABLE t ADD INDEX i (a))", "ALTER TABLE t ADD INDEX i (a);DROP TABLE t",
           "ALTER TABLE t ENGINE=MyISAM", "ALTER TABLE t COMMENT='x' DEFAULT CHARSET=latin1",            "ALTER TABLE t CONVERT TO CHARACTER SET latin1", "ALTER TABLE t RENAME TO u", "ALTER TABLE t RENAME u",
           "ALTER TABLE t RENAME COLUMN a TO b", "ALTER TABLE t ALTER COLUMN a SET DEFAULT 1", "ALTER TABLE t ALTER a DROP DEFAULT",
           "ALTER IGNORE TABLE t ADD UNIQUE (a)", "ALTER TABLE t MODIFY a INT", "ALTER TABLE t ORDER BY a",
           "ALTER TABLE t DROP PARTITION p", "ALTER TABLE t DISCARD TABLESPACE", "ALTER TABLE t FORCE, DROP COLUMN a"})
    Check(!myduck::cdc::SkipDdl(query, "app"), std::string("skipped: ") + query);
}
}

int main()
{
  try
  {
    Supported();
    Rejected();
    Names();
    Changes();
    Filtered();
    Boundaries();
    Skipped();
    std::cout << "CDC DDL tests passed\n";
    return 0;
  }
  catch (const std::exception &error)
  {
    std::cerr << error.what() << '\n';
    return 1;
  }
}
