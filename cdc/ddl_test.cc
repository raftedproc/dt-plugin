#include "ddl.h"
#include "layout.h"
#include "skip_ddl.h"
#include "table_filter.h"

#include <iostream>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

using myduck::cdc::PlanDdl;
using myduck::cdc::PlanFilteredDdl;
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
  Check(plan.operation == operation && plan.table == table && plan.new_table == next, input);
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
  Good("CREATE TABLE t (id INT PRIMARY KEY) /*!50100 PARTITION BY HASH (id) PARTITIONS 2 */ /*!80000 X */",
       "CREATE TABLE `app`.`t` (`id` INT PRIMARY KEY) ENGINE=DuckDB", "CREATE");
  Good("DROP /*! TABLE */ /*M!100100 IF EXISTS */ t", "DROP TABLE IF EXISTS `app`.`t`", "DROP");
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
void Extended()
{
  const std::vector<std::pair<std::string, std::string>> cases = {
      {"DROP TABLE t, u",
       "DROP TABLE `app`.`t`, `app`.`u`"},
      {"CREATE OR REPLACE TABLE t (x INT)",
       "CREATE OR REPLACE TABLE `app`.`t` (`x` INT) ENGINE=DuckDB"},
      {"CREATE TABLE t LIKE u",
       "CREATE TABLE `app`.`t` LIKE `app`.`u`"},
      {"CREATE TABLE t (x INT) PARTITION BY HASH(x) PARTITIONS 2",
       "CREATE TABLE `app`.`t` (`x` INT) ENGINE=DuckDB"},
      {"CREATE TABLE t (x INT) ENGINE=MyISAM",
       "CREATE TABLE `app`.`t` (`x` INT) ENGINE=DuckDB"},
      {"CREATE TABLE t (x INT) DATA DIRECTORY='/tmp'",
       "CREATE TABLE `app`.`t` (`x` INT) ENGINE=DuckDB"},
      {"CREATE TABLE t (x INT) TABLESPACE ts",
       "CREATE TABLE `app`.`t` (`x` INT) ENGINE=DuckDB"},
      {"CREATE TABLE t (x INT COMMENT 'x')",
       "CREATE TABLE `app`.`t` (`x` INT COMMENT 'x') ENGINE=DuckDB"},
      {"CREATE TABLE t (x INT, KEY ix(x DESC))",
       "CREATE TABLE `app`.`t` (`x` INT, KEY `ix` (`x`)) ENGINE=DuckDB"},
      {"CREATE TABLE t (x INT, FOREIGN KEY(x) REFERENCES other.t(x))",
       "CREATE TABLE `app`.`t` (`x` INT) ENGINE=DuckDB"},
      {"CREATE TABLE t (x INT REFERENCES other.t(x))",
       "CREATE TABLE `app`.`t` (`x` INT) ENGINE=DuckDB"},
      {"CREATE TABLE t (x INT CHECK(x>0))",
       "CREATE TABLE `app`.`t` (`x` INT) ENGINE=DuckDB"},
      {"CREATE TABLE t (x INT, CHECK(x))",
       "CREATE TABLE `app`.`t` (`x` INT) ENGINE=DuckDB"},
      {"CREATE TABLE t (x INT, CONSTRAINT c PRIMARY KEY(x))",
       "CREATE TABLE `app`.`t` (`x` INT, PRIMARY KEY (`x`)) ENGINE=DuckDB"},
      {"CREATE TABLE t (x INT, UNIQUE KEY ix(x))",
       "CREATE TABLE `app`.`t` (`x` INT) ENGINE=DuckDB"},
      {"CREATE TABLE t (x INT GENERATED ALWAYS AS (1))",
       "CREATE TABLE `app`.`t` (`x` INT GENERATED ALWAYS AS (1) VIRTUAL) ENGINE=DuckDB"},
      {"CREATE TABLE t (x INT AS (1))",
       "CREATE TABLE `app`.`t` (`x` INT GENERATED ALWAYS AS (1) VIRTUAL) ENGINE=DuckDB"},
      {"CREATE TABLE t (x INT DEFAULT (1))",
       "CREATE TABLE `app`.`t` (`x` INT DEFAULT (1)) ENGINE=DuckDB"},
      {"CREATE TABLE t (x TEXT DEFAULT load_file('/tmp/x'))",
       "CREATE TABLE `app`.`t` (`x` TEXT DEFAULT LOAD_FILE('/tmp/x')) ENGINE=DuckDB"},
      {"CREATE TABLE t (x TIMESTAMP)",
       "CREATE TABLE `app`.`t` (`x` TIMESTAMP) ENGINE=DuckDB"},
      {"ALTER TABLE t ADD COLUMN x TIMESTAMP NULL",
       "ALTER TABLE `app`.`t` ADD COLUMN `x` TIMESTAMP NULL"},
      {"ALTER TABLE t ADD COLUMN x TIMESTAMP DEFAULT '2020-01-01 00:00:00'",
       "ALTER TABLE `app`.`t` ADD COLUMN `x` TIMESTAMP DEFAULT '2020-01-01 00:00:00'"},
      {"CREATE TABLE t (x TIMESTAMP DEFAULT CURRENT_TIMESTAMP)",
       "CREATE TABLE `app`.`t` (`x` TIMESTAMP DEFAULT CURRENT_TIMESTAMP) ENGINE=DuckDB"},
      {"CREATE TABLE t (x INT DEFAULT rand())",
       "CREATE TABLE `app`.`t` (`x` INT DEFAULT RAND()) ENGINE=DuckDB"},
      {"CREATE TABLE t (x INT DEFAULT abs(1))",
       "CREATE TABLE `app`.`t` (`x` INT DEFAULT ABS(1)) ENGINE=DuckDB"},
      {"CREATE TABLE t (x INT DEFAULT 0x10)",
       "CREATE TABLE `app`.`t` (`x` INT DEFAULT 0x10) ENGINE=DuckDB"},
      {"CREATE TABLE t (x INT DEFAULT 1e2)",
       "CREATE TABLE `app`.`t` (`x` INT DEFAULT 1e2) ENGINE=DuckDB"},
      {"CREATE TABLE t (x TEXT DEFAULT \"x\")",
       "CREATE TABLE `app`.`t` (`x` TEXT DEFAULT 'x') ENGINE=DuckDB"},
      {"CREATE TABLE t (x TEXT DEFAULT 'x\\y')",
       "CREATE TABLE `app`.`t` (`x` TEXT DEFAULT 'x\\y') ENGINE=DuckDB"},
      {"CREATE TABLE t (x TEXT DEFAULT 'x' 'y')",
       "CREATE TABLE `app`.`t` (`x` TEXT DEFAULT 'xy') ENGINE=DuckDB"},
      {"CREATE TABLE t (x ENUM('a'))",
       "CREATE TABLE `app`.`t` (`x` ENUM('a')) ENGINE=DuckDB"},
      {"CREATE TABLE t (x JSON)",
       "CREATE TABLE `app`.`t` (`x` LONGTEXT CHARACTER SET utf8mb4 COLLATE `utf8mb4_bin`) ENGINE=DuckDB"},
      {"CREATE TABLE t (x INT(0))",
       "CREATE TABLE `app`.`t` (`x` INT(0)) ENGINE=DuckDB"},
      {"CREATE TABLE t (x VARCHAR(0))",
       "CREATE TABLE `app`.`t` (`x` VARCHAR(0)) ENGINE=DuckDB"},
      {"CREATE TABLE t (x DOUBLE(5,2))",
       "CREATE TABLE `app`.`t` (`x` DOUBLE(5,2)) ENGINE=DuckDB"},
      {"CREATE TABLE t (x INT ZEROFILL)",
       "CREATE TABLE `app`.`t` (`x` INT UNSIGNED ZEROFILL) ENGINE=DuckDB"},
      {"ALTER TABLE t ADD COLUMN x INT NOT NULL",
       "ALTER TABLE `app`.`t` ADD COLUMN `x` INT NOT NULL"},
      {"ALTER TABLE t ADD x INT FIRST",
       "ALTER TABLE `app`.`t` ADD COLUMN `x` INT FIRST"},
      {"ALTER TABLE t ADD x INT AFTER y",
       "ALTER TABLE `app`.`t` ADD COLUMN `x` INT AFTER `y`"},
      {"ALTER TABLE t ADD x INT, ADD y INT",
       "ALTER TABLE `app`.`t` ADD COLUMN `x` INT, ADD COLUMN `y` INT"},
      {"ALTER TABLE t ADD x INT PRIMARY KEY",
       "ALTER TABLE `app`.`t` ADD COLUMN `x` INT PRIMARY KEY"},
      {"ALTER TABLE t ADD x INT AUTO_INCREMENT",
       "ALTER TABLE `app`.`t` ADD COLUMN `x` INT AUTO_INCREMENT"},
      {"ALTER TABLE t ADD KEY ix(x)",
       "ALTER TABLE `app`.`t`"},
      {"ALTER TABLE t DROP PRIMARY KEY",
       "ALTER TABLE `app`.`t` DROP PRIMARY KEY"},
      {"ALTER TABLE t DROP KEY ix",
       "ALTER TABLE `app`.`t`"},
      {"ALTER TABLE t DROP INDEX ix",
       "ALTER TABLE `app`.`t`"},
      {"ALTER TABLE t DROP FOREIGN KEY fk",
       "ALTER TABLE `app`.`t`"},
      {"ALTER TABLE t DROP CONSTRAINT c",
       "ALTER TABLE `app`.`t`"},
      {"ALTER TABLE t DROP PARTITION p",
       "ALTER TABLE `app`.`t`"},
      {"ALTER TABLE t DROP COLUMN x CASCADE",
       "ALTER TABLE `app`.`t` DROP COLUMN `x`"},
      {"ALTER TABLE t DROP x, DROP y",
       "ALTER TABLE `app`.`t` DROP COLUMN `x`, DROP COLUMN `y`"},
      {"ALTER TABLE t ENGINE=InnoDB",
       "ALTER TABLE `app`.`t`"},
      {"ALTER TABLE t MODIFY x INT",
       "ALTER TABLE `app`.`t` MODIFY COLUMN `x` INT"},
      {"ALTER TABLE t CHANGE x y INT",
       "ALTER TABLE `app`.`t` CHANGE COLUMN `x` `y` INT"},
      {"ALTER TABLE t RENAME TO u",
       "RENAME TABLE `app`.`t` TO `app`.`u`"}};
  for (const auto &entry : cases)
  {
    const auto sql = PlanDdl(entry.first, "app", "app").sql;
    Check(sql == entry.second, entry.first + " -> " + sql);
  }
}
void Clauses()
{
  const auto alter = [](const std::string &clauses, const std::string &expected, uint64_t mode = 0) {
    myduck::cdc::DdlCollations source;
    source.sql_mode = mode;
    auto plan = PlanDdl("ALTER TABLE t " + clauses, "app", "app", false, source);
    Check(plan.body == expected, clauses + " -> " + plan.body);
    source.sql_mode = myduck::cdc::kNoBackslashEscapes;
    if (!plan.nothing) Check(PlanDdl(plan.sql, "", "app", false, source).body == expected, "canonical: " + clauses);
    return plan;
  };
  auto plan = alter("ADD a INT NOT NULL DEFAULT 0 AFTER v, ADD COLUMN IF NOT EXISTS (b TEXT, c DATE), DROP d, DROP COLUMN IF EXISTS e",
                    " ADD COLUMN `a` INT NOT NULL DEFAULT 0 AFTER `v`, ADD COLUMN IF NOT EXISTS `b` TEXT, "
                    "ADD COLUMN IF NOT EXISTS `c` DATE, DROP COLUMN `d`, DROP COLUMN IF EXISTS `e`");
  Check(!plan.converts && plan.changed.empty(), "added columns convert nothing");
  Check(alter("ADD a INT NOT NULL", " ADD COLUMN `a` INT NOT NULL").converts, "an implicit default");
  plan = alter("MODIFY v BIGINT UNSIGNED FIRST, CHANGE COLUMN s `s 2` varchar(50) NOT NULL COMMENT 'it\\'s \\n \\%', RENAME COLUMN x TO y",
               " MODIFY COLUMN `v` BIGINT UNSIGNED FIRST, CHANGE COLUMN `s` `s 2` VARCHAR(50) NOT NULL COMMENT 'it''s \n \\%', "
               "RENAME COLUMN `x` TO `y`");
  Check(plan.changed == std::vector<std::pair<std::string, std::string>>{{"v", "v"}, {"s", "s 2"}, {"x", "y"}}, "changed");
  alter("ALTER v SET DEFAULT 5, ALTER COLUMN w DROP DEFAULT, ALTER z SET DEFAULT (1 + 2)",
        " ALTER COLUMN `v` SET DEFAULT 5, ALTER COLUMN `w` DROP DEFAULT, ALTER COLUMN `z` SET DEFAULT (1 + 2)");
  alter("ADD a INT, ADD INDEX i(a), ADD UNIQUE (b(10) DESC), DROP KEY k, ALGORITHM=INPLACE, LOCK=NONE, ENGINE=InnoDB, "
        "ROW_FORMAT=DYNAMIC STATS_PERSISTENT=1, COMMENT='x', ADD CONSTRAINT c CHECK (a > 0), ORDER BY a, b",
        " ADD COLUMN `a` INT, COMMENT='x'");
  plan = alter("ADD CONSTRAINT fk FOREIGN KEY (a, b) REFERENCES p (x, y) ON DELETE CASCADE ON UPDATE SET NULL, DROP FOREIGN KEY old", "");
  Check(plan.nothing && plan.add_keys.size() == 1 && plan.add_keys[0].name == "fk" && plan.add_keys[0].parent.table == "p" &&
        plan.add_keys[0].parent.database == "app" && plan.add_keys[0].columns == std::vector<std::string>{"a", "b"} &&
        plan.add_keys[0].referenced == std::vector<std::string>{"x", "y"} && plan.add_keys[0].on_delete == "CASCADE" &&
        plan.add_keys[0].on_update == "SET NULL" && plan.drop_keys == std::vector<std::string>{"old"}, "foreign keys");
  Check(alter("CONVERT TO CHARACTER SET utf8mb4 COLLATE utf8mb4_bin",
              " CONVERT TO CHARACTER SET utf8mb4 COLLATE `utf8mb4_bin`").converts, "CONVERT TO");
  alter("ADD PARTITION (PARTITION p VALUES LESS THAN (10))", "");
  alter("REMOVE PARTITIONING", "");
  for (const std::string clause : {"ADD n INT AUTO_INCREMENT UNIQUE", "ADD u CHAR(36) DEFAULT uuid()"})
    Check(!PlanDdl("ALTER TABLE t " + clause, "app", "app").needs_empty.empty(), "needs an empty table: " + clause);
  for (const std::string value : {"NOW()", "CONCAT('a', 'b')", "(1 + ABS(-2))"})
    Check(PlanDdl("ALTER TABLE t ADD n TEXT DEFAULT " + value, "app", "app").needs_empty.empty(), value + " is known");
  Check(!PlanDdl("ALTER IGNORE TABLE t ADD UNIQUE (a), RENAME TO n", "app", "app").needs_empty.empty(), "IGNORE and a new name");
  alter("ADD a REAL, ADD b VARCHAR2(5), ADD c DATE, ADD d NUMBER(5,2)",
        " ADD COLUMN `a` DOUBLE, ADD COLUMN `b` VARCHAR(5), ADD COLUMN `c` DATETIME, ADD COLUMN `d` DECIMAL(5,2)", 512);
  alter("ADD a REAL, ADD \"b c\" INT", " ADD COLUMN `a` FLOAT, ADD COLUMN `b c` INT", 5);
  plan = PlanDdl("ALTER TABLE t ADD a INT, RENAME TO app.n", "app", "app");
  Check(plan.operation == "ALTER" && plan.new_table == "n" && plan.renames.size() == 1 &&
        plan.sql == "ALTER TABLE `app`.`t` ADD COLUMN `a` INT, RENAME TO `app`.`n`", plan.sql);
  Check(PlanDdl("ALTER TABLE t ADD INDEX(a), RENAME n", "app", "app").operation == "RENAME", "an index and a new name");

  const auto create = [](const std::string &columns, const std::string &expected) {
    const auto made = PlanDdl("CREATE TABLE t (" + columns, "app", "app");
    Check(made.body == expected, columns + " -> " + made.body);
    Check(PlanDdl(made.sql, "", "app").body == expected, "canonical: " + columns);
    return made;
  };
  create("id int(10) unsigned NOT NULL AUTO_INCREMENT COMMENT 'x', a enum('a','b''c') NOT NULL DEFAULT 'a', b set('x','y') DEFAULT NULL, "
         "j json, k longtext CHECK (json_valid(`k`)), f float(7,2), y year(4), z bit(1) DEFAULT b'0', PRIMARY KEY (id), "
         "UNIQUE KEY u (a), KEY i (b, id), FULLTEXT KEY ft (k), CONSTRAINT c CHECK (id > 0)) ENGINE=InnoDB AUTO_INCREMENT=7 "
         "DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci ROW_FORMAT=COMPRESSED KEY_BLOCK_SIZE=8 COMMENT='it''s'",
         " (`id` INT(10) UNSIGNED NOT NULL AUTO_INCREMENT COMMENT 'x', `a` ENUM('a','b''c') NOT NULL DEFAULT 'a', "
         "`b` SET('x','y') DEFAULT NULL, `j` LONGTEXT CHARACTER SET utf8mb4 COLLATE `utf8mb4_bin`, `k` LONGTEXT, `f` FLOAT(7,2), `y` YEAR(4), `z` BIT(1) DEFAULT b'0', "
         "PRIMARY KEY (`id`), KEY `i` (`b`, `id`)) ENGINE=DuckDB DEFAULT CHARSET=utf8mb4 COLLATE=`utf8mb4_unicode_ci` COMMENT='it''s'");
  create("a INT AUTO_INCREMENT, b INT, PRIMARY KEY (b), UNIQUE (a))",
         " (`a` INT AUTO_INCREMENT, `b` INT, PRIMARY KEY (`b`), KEY `a` (`a`)) ENGINE=DuckDB");
  create("id SERIAL, PRIMARY KEY(id))", " (`id` BIGINT UNSIGNED NOT NULL AUTO_INCREMENT, PRIMARY KEY (`id`)) ENGINE=DuckDB");
  create("id INT PRIMARY KEY, g INT AS (id + 1) STORED, v TIMESTAMP(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE NOW(3))",
         " (`id` INT PRIMARY KEY, `g` INT GENERATED ALWAYS AS (id + 1) STORED, "
         "`v` TIMESTAMP(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE NOW(3)) ENGINE=DuckDB");
  create("a VARCHAR(100), PRIMARY KEY (a(10))) PARTITION BY RANGE (x) (PARTITION p VALUES LESS THAN (5))",
         " (`a` VARCHAR(100), PRIMARY KEY (`a`(10))) ENGINE=DuckDB");
  create("a DOUBLE PRECISION, b CHARACTER VARYING(5), c NATIONAL CHAR(3), d LONG, e DEC(5,1) ZEROFILL)",
         " (`a` DOUBLE, `b` VARCHAR(5), `c` CHAR(3) CHARACTER SET utf8mb3, `d` MEDIUMTEXT, `e` DECIMAL(5,1) UNSIGNED ZEROFILL) ENGINE=DuckDB");
  myduck::cdc::DdlCollations old;
  old.explicit_timestamp = false;
  Check(PlanDdl("CREATE TABLE t (a TIMESTAMP, b TIMESTAMP, c TIMESTAMP NULL)", "app", "app", false, old).body ==
        " (`a` TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP, "
        "`b` TIMESTAMP NOT NULL DEFAULT '0000-00-00 00:00:00', `c` TIMESTAMP NULL) ENGINE=DuckDB", "implicit TIMESTAMP defaults");
  Check(PlanDdl("ALTER TABLE t ADD a TIMESTAMP, MODIFY d TIMESTAMP NOT NULL, MODIFY e TIMESTAMP", "app", "app", false, old).body ==
        " ADD COLUMN `a` TIMESTAMP NOT NULL DEFAULT '0000-00-00 00:00:00', MODIFY COLUMN `d` TIMESTAMP NOT NULL "
        "DEFAULT '0000-00-00 00:00:00', MODIFY COLUMN `e` TIMESTAMP NOT NULL DEFAULT '0000-00-00 00:00:00'", "TIMESTAMP after others");
  old.first_timestamp = "D";
  Check(PlanDdl("ALTER TABLE t MODIFY d TIMESTAMP NOT NULL", "app", "app", false, old).body == " MODIFY COLUMN `d` TIMESTAMP NOT NULL "
        "DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP", "the first TIMESTAMP");
  Check(PlanDdl("CREATE TABLE t (a INT DEFAULT nextval(s), b INT DEFAULT NEXT VALUE FOR x.s)", "app", "app").body ==
        " (`a` INT, `b` INT) ENGINE=DuckDB", "defaults from a sequence");
  for (const std::string &query : std::vector<std::string>{"CREATE TABLE t (a POINT)", "CREATE TABLE t (a INT) ENGINE=CONNECT", "CREATE TABLE t (a FOO)",
                                  "ALTER TABLE t EXCHANGE PARTITION p WITH TABLE u",
                                  "ALTER TABLE t CONVERT PARTITION p TO TABLE u", "ALTER TABLE t ADD a INT ADD b INT",
                                  "CREATE TABLE t (a INT) UNION=(u)"})
    Bad(query);
}
using Texts = std::vector<std::pair<std::string, std::string>>;
void Charsets()
{
  const auto plan = [](const std::string &query, const std::string &table, const std::string &expected, const Texts &texts) {
    myduck::cdc::DdlCollations source;
    source.table = table;
    const auto made = PlanDdl(query, "app", "app", false, source);
    Check(made.body == expected, query + " -> " + made.body);
    std::string found;
    for (const auto &text : made.texts) found += text.first + "=" + text.second + " ";
    Check(made.texts == texts, query + ": " + found);
    return made;
  };
  Check(plan("CREATE TABLE t (a VARCHAR(5), b TEXT, c TINYTEXT NOT NULL, d VARCHAR(20000), e ENUM('x'), f CHAR(2) CHARSET utf8mb4 "
             "COLLATE utf8mb4_bin, g INT, h MEDIUMTEXT COLLATE cp1251_general_cs, i VARCHAR(3) CHARSET binary) CHARSET=latin1", "",
             " (`a` VARCHAR(5), `b` MEDIUMTEXT, `c` TEXT NOT NULL, `d` MEDIUMTEXT, `e` ENUM('x'), `f` CHAR(2) CHARACTER SET utf8mb4 "
             "COLLATE `utf8mb4_bin`, `g` INT, `h` LONGTEXT CHARACTER SET utf8mb4 COLLATE `utf8mb4_bin`, `i` VARBINARY(3)) "
             "ENGINE=DuckDB DEFAULT CHARSET=utf8mb4 COLLATE=`utf8mb4_swedish_ci`",
             {{"a", "latin1"}, {"b", "latin1"}, {"c", "latin1"}, {"d", "latin1"}, {"e", ""}, {"f", ""}, {"g", ""},
              {"h", "cp1251"}, {"i", ""}}).collation == "latin1_swedish_ci", "table default");
  plan("CREATE TABLE t (a CHAR(5))", "cp1251_bin", " (`a` CHAR(5)) ENGINE=DuckDB COLLATE=`utf8mb4_bin`", {{"a", "cp1251"}});
  plan("ALTER TABLE t ADD a TEXT, MODIFY b VARCHAR(3) CHARSET latin1 COLLATE latin1_german2_ci", "latin1_swedish_ci",
       " ADD COLUMN `a` MEDIUMTEXT, MODIFY COLUMN `b` VARCHAR(3) CHARACTER SET utf8mb4 COLLATE `utf8mb4_german2_ci`",
       {{"a", "latin1"}, {"b", "latin1"}});
  Check(plan("ALTER TABLE t CONVERT TO CHARACTER SET cp1251", "", " CONVERT TO CHARACTER SET utf8mb4 COLLATE `utf8mb4_general_ci`",
             {}).convert_charset == "cp1251", "converted table");
  plan("ALTER TABLE t ADD a TEXT, DEFAULT CHARSET=utf8mb4", "latin1_swedish_ci", " ADD COLUMN `a` TEXT, DEFAULT CHARACTER SET utf8mb4", {{"a", ""}});
  plan("ALTER TABLE t CONVERT TO CHARACTER SET latin1, ADD a TINYTEXT DEFAULT x'E9'", "utf8mb4_bin",
       " CONVERT TO CHARACTER SET utf8mb4 COLLATE `utf8mb4_swedish_ci`, ADD COLUMN `a` TEXT DEFAULT _latin1 x'E9'", {{"a", "latin1"}});
  Check(plan("ALTER TABLE t DEFAULT CHARSET latin1", "", " DEFAULT CHARACTER SET utf8mb4 COLLATE `utf8mb4_swedish_ci`",
             {}).collation == "latin1_swedish_ci", "new default");
}
void Following()
{
  using myduck::cdc::Layouts;
  Layouts layouts;
  const auto follow = [&](const std::string &query, const std::string &table = "") {
    myduck::cdc::DdlCollations source;
    source.table = table;
    return layouts.Follow(PlanDdl(query, "app", "app", false, source), false,
                          [](const myduck::cdc::TableKey &) { return std::vector<std::string>{"A", "b"}; });
  };
  const auto charset = [&](const std::string &table, const std::string &column) {
    const auto *layout = layouts.Find({"app", table});
    if (!layout) return std::string("none");
    const auto found = layout->charsets.find(column);
    return found == layout->charsets.end() ? std::string() : found->second;
  };
  Check(!follow("CREATE TABLE t (id INT, v TEXT)", "utf8mb4_bin") && charset("t", "v") == "none", "a UTF-8 table");
  Check(follow("CREATE TABLE t (id INT, V TEXT, w TEXT CHARSET utf8mb4)", "latin1_swedish_ci") && charset("t", "v") == "latin1" &&
        charset("t", "w").empty(), "a latin1 table");
  Check(follow("ALTER TABLE t CHANGE v w TEXT CHARSET cp1251, CHANGE w v INT, ADD x CHAR(3)", "latin1_swedish_ci") &&
        charset("t", "w") == "cp1251" && charset("t", "v").empty() && charset("t", "x") == "latin1", "changed columns");
  follow("CREATE TABLE w (a TEXT, c TEXT CHARSET latin1 COMPRESSED)");
  follow("ALTER TABLE w DROP COLUMN c");
  follow("ALTER TABLE w RENAME COLUMN a TO c");
  Check(charset("w", "c") == "none", "a dropped column leaves nothing behind");
  Check(follow("ALTER TABLE t RENAME COLUMN x TO y") && charset("t", "y") == "latin1" && charset("t", "x").empty(), "renamed column");
  Check(follow("CREATE TABLE n LIKE t") && charset("n", "y") == "latin1", "LIKE");
  Check(follow("RENAME TABLE t TO o, n TO t, o TO n") == false && follow("ALTER TABLE t RENAME TO z") && charset("z", "y") == "latin1" &&
        charset("t", "y") == "none", "renamed table");
  layouts = Layouts::Load(layouts.Store(), false);
  Check(charset("z", "w") == "cp1251" && layouts.Find({"app", "z"})->collation == "latin1_swedish_ci", "stored");
  Check(follow("ALTER TABLE z CONVERT TO CHARACTER SET utf8mb4") && charset("z", "w") == "*", "converted to UTF-8");
  Check(follow("ALTER TABLE z CONVERT TO CHARACTER SET latin1") && charset("z", "a") == "latin1", "converted back");
  follow("CREATE TABLE v (id INT PRIMARY KEY, a TEXT COMPRESSED, s TIMESTAMP(6) GENERATED ALWAYS AS ROW START, "
         "e TIMESTAMP(6) AS ROW END INVISIBLE, PERIOD FOR SYSTEM_TIME (s, e)) WITH SYSTEM VERSIONING");
  follow("ALTER TABLE v CHANGE e f TIMESTAMP(6) GENERATED ALWAYS AS ROW END, RENAME COLUMN a TO b");
  layouts = Layouts::Load(layouts.Store(), false);
  const auto *versioned = layouts.Find({"app", "v"});
  Check(versioned && versioned->versioned && versioned->row_end == "f" && versioned->compressed == std::set<std::string>{"b"}, "versioned table");
  follow("ALTER TABLE v MODIFY b TEXT, DROP SYSTEM VERSIONING, DROP PERIOD FOR SYSTEM_TIME, DROP s, DROP f");
  Check(!layouts.Find({"app", "v"}) && PlanDdl("ALTER TABLE v ADD SYSTEM VERSIONING", "app", "app").nothing &&
        !PlanDdl("ALTER TABLE v ADD s TIMESTAMP(6) GENERATED ALWAYS AS ROW START", "app", "app").needs_empty.empty(), "no versions");
  Check(PlanDdl("CREATE TABLE v (s TIMESTAMP(6) GENERATED ALWAYS AS ROW START, x INT WITH SYSTEM VERSIONING)", "app", "app").body ==
        " (`s` TIMESTAMP(6) NOT NULL, `x` INT) ENGINE=DuckDB", "period column");
  myduck::cdc::DdlPlan sequence;
  sequence.new_sequences = {{"app", "s"}, {"app", "q"}};
  Check(layouts.Follow(sequence, false, {}) && layouts.IsSequence({"app", "s"}), "sequence");
  sequence = {};
  sequence.dropped_sequences = {{"app", "q"}};
  sequence.renamed_sequences = {{{"app", "s"}, {"app", "r"}}};
  Check(layouts.Follow(sequence, false, {}) && !layouts.IsSequence({"app", "s"}) && !layouts.IsSequence({"app", "q"}) &&
        Layouts::Load(layouts.Store(), false).IsSequence({"app", "r"}), "sequences moved");
  Check(follow("CREATE DATABASE app CHARSET latin1") && *layouts.Database("app") == "latin1_swedish_ci" &&
        Layouts::Load(layouts.Store(), false).Database("app") && follow("ALTER DATABASE app COLLATE utf8mb4_bin") &&
        *layouts.Database("app") == "utf8mb4_bin", "databases");
  follow("CREATE DATABASE IF NOT EXISTS app CHARSET latin1");
  Check(*layouts.Database("app") == "utf8mb4_bin", "a database that was there");
  {
    Layouts source;
    myduck::cdc::TableLayout latin;
    latin.charsets["v"] = "latin1";
    source.Set({"app", "x"}, latin);
    source.ReadAt("0-1-9,3-2-4");
    source = Layouts::Load(source.Store(), false);
    Check(source.Pending() && source.Backlog(0, 9) && !source.Backlog(0, 10) && source.Backlog(3, 4) && !source.Backlog(1, 1), "backlog");
    const auto old = [&](const std::string &query) {
      auto plan = PlanDdl(query, "app", "app");
      plan.backlog = true;
      return source.Follow(plan, false, {});
    };
    old("RENAME TABLE x TO y");
    old("CREATE TABLE n (v TEXT CHARSET cp1251)");
    old("RENAME TABLE n TO m");
    Check(source.Find({"app", "y"}) && !source.Certain({"app", "y"}, true) && source.Certain({"app", "m"}, true) &&
          source.Certain({"app", "y"}, false), "tables of the backlog");
    source = Layouts::Load(source.Store(), false);
    source.Finish();
    Check(source.Find({"app", "x"}) && !source.Find({"app", "y"}) && !source.Find({"app", "m"}) && !source.Pending() && source.Backlog(0, 9) &&
          !old("RENAME TABLE x TO y") && source.Find({"app", "x"}), "the state that was read");
  }
  auto emptied = layouts;
  Check(emptied.Follow(PlanDdl("DROP DATABASE app", "app", "app"), false, {}) && emptied.Store() == Layouts().Store(), "DROP DATABASE");
  follow("CREATE OR REPLACE DATABASE app COLLATE utf8mb4_bin");
  Check(charset("n", "y") == "none", "a replaced database");
  layouts = Layouts();
  follow("CREATE TABLE n (y TEXT)", "latin1_bin");
  follow("CREATE TABLE z (y TEXT)", "latin1_bin");
  Check(follow("DROP TABLE n, z") && charset("n", "y") == "none" && layouts.Store() == Layouts().Store(), "dropped");
}
void PartitionRows()
{
  using myduck::cdc::Layouts;
  Layouts layouts;
  const auto plan = [&](const std::string &query, size_t columns = 1) {
    myduck::cdc::DdlCollations source;
    source.partition_columns = columns;
    return PlanDdl(query, "app", "app", false, source);
  };
  const auto follow = [&](const std::string &query, size_t columns = 1) { layouts.Follow(plan(query, columns), false, {}); };
  const auto rows = [&](const std::string &clause) {
    std::string condition;
    const auto *layout = layouts.Find({"app", "t"});
    return layout && layout->PartitionRows(plan("ALTER TABLE t " + clause), condition) ? condition : std::string("unknown");
  };
  const auto same = [&](const std::string &clause, const std::string &expected) {
    Check(rows(clause) == expected, clause + " -> " + rows(clause));
  };
  follow("CREATE TABLE t (id INT) PARTITION BY RANGE (id) (PARTITION a VALUES LESS THAN (5) ENGINE = InnoDB, PARTITION b VALUES LESS THAN (-1), "
         "PARTITION m VALUES LESS THAN MAXVALUE)");
  same("DROP PARTITION a", "FALSE OR (((id) IS NULL OR (id)<5))");
  same("DROP PARTITION B, m", "FALSE OR (((id) IS NULL OR (id)<-1) AND NOT ((id) IS NULL OR (id)<5)) OR (TRUE AND NOT ((id) IS NULL OR (id)<-1))");
  same("TRUNCATE PARTITION ALL", "TRUE");
  same("DROP PARTITION x", "unknown");
  same("DROP PARTITION IF EXISTS x", "FALSE");
  follow("ALTER TABLE t DROP PARTITION a");
  layouts = Layouts::Load(layouts.Store(), false);
  same("DROP PARTITION b", "FALSE OR (((id) IS NULL OR (id)<-1))");
  follow("ALTER TABLE t REORGANIZE PARTITION m INTO (PARTITION c VALUES LESS THAN (7), PARTITION d VALUES LESS THAN (9))");
  same("TRUNCATE PARTITION c", "FALSE OR (((id) IS NULL OR (id)<7) AND NOT ((id) IS NULL OR (id)<-1))");
  follow("ALTER TABLE t ADD PARTITION (PARTITION e VALUES LESS THAN (11))");
  same("TRUNCATE PARTITION e", "FALSE OR (((id) IS NULL OR (id)<11) AND NOT ((id) IS NULL OR (id)<9))");
  follow("ALTER TABLE t PARTITION BY LIST (id % 3) (PARTITION a VALUES IN (1, NULL), PARTITION b DEFAULT)");
  same("DROP PARTITION a", "FALSE OR (((id % 3) IS NOT NULL AND (id % 3)=1) OR ((id % 3) IS NULL))");
  same("DROP PARTITION b", "FALSE OR NOT (((id % 3) IS NOT NULL AND (id % 3)=1) OR ((id % 3) IS NULL))");
  follow("ALTER TABLE t PARTITION BY RANGE COLUMNS (a, b) (PARTITION x VALUES LESS THAN (1, '2024-01-01'), PARTITION y VALUES LESS THAN (2, MAXVALUE))");
  same("DROP PARTITION x", "FALSE OR (((`a` IS NULL OR `a`<1) OR (`a`=1 AND (`b` IS NULL OR `b`<'2024-01-01'))))");
  follow("ALTER TABLE t PARTITION BY LIST COLUMNS (a, b) (PARTITION x VALUES IN ((1, 'q'), (2, NULL)))");
  follow("ALTER TABLE t ADD PARTITION (PARTITION y VALUES IN ((3, 'z')))", 2);
  same("DROP PARTITION y", "FALSE OR ((`a` IS NOT NULL AND `a`=3 AND `b` IS NOT NULL AND `b`='z'))");
  follow("ALTER TABLE t PARTITION BY HASH (id) PARTITIONS 3");
  follow("ALTER TABLE t ADD PARTITION PARTITIONS 2");
  follow("ALTER TABLE t COALESCE PARTITION 1");
  const std::string hashed = "COALESCE(CASE WHEN (id)>9223372036854775807 THEN (18446744073709551615-(id)+1)%4 ELSE ABS((id)%4) END,0)=";
  same("TRUNCATE PARTITION p3", "FALSE OR " + hashed + "3");
  same("TRUNCATE PARTITION p4", "unknown");
  follow("ALTER TABLE t PARTITION BY HASH (id) (PARTITION aa, PARTITION bb)");
  follow("ALTER TABLE t ADD PARTITION PARTITIONS 2");
  same("TRUNCATE PARTITION p2, bb", "FALSE OR " + hashed + "2 OR " + hashed + "1");
  follow("ALTER TABLE t PARTITION BY LINEAR HASH (id) PARTITIONS 5");
  same("TRUNCATE PARTITION p2", "FALSE OR COALESCE(CASE WHEN ((id)&7)>=5 THEN ((id)&3) ELSE ((id)&7) END,0)=2");
  follow("ALTER TABLE t PARTITION BY KEY (id) PARTITIONS 3");
  same("TRUNCATE PARTITION p1", "unknown");
  follow("CREATE TABLE t (a INT, b INT) PARTITION BY RANGE (a + ABS(b)) (PARTITION x VALUES LESS THAN (3))");
  follow("ALTER TABLE t RENAME COLUMN a TO b, CHANGE b `a``` INT");
  same("DROP PARTITION x", "FALSE OR (((`b` + ABS(`a```)) IS NULL OR (`b` + ABS(`a```))<3))");
  follow("CREATE TABLE t (a INT) WITH SYSTEM VERSIONING PARTITION BY SYSTEM_TIME (PARTITION h HISTORY, PARTITION c CURRENT)");
  layouts = Layouts::Load(layouts.Store(), false);
  same("TRUNCATE PARTITION h", "FALSE");
  same("TRUNCATE PARTITION h, C", "TRUE");
  same("DROP PARTITION c", "FALSE");
  follow("ALTER TABLE t REORGANIZE PARTITION c INTO (PARTITION h2 HISTORY, PARTITION c2 CURRENT)");
  same("TRUNCATE PARTITION c2", "TRUE");
  follow("CREATE TABLE t (a INT) WITH SYSTEM VERSIONING PARTITION BY SYSTEM_TIME LIMIT 100 PARTITIONS 3");
  follow("ALTER TABLE t ADD PARTITION (PARTITION p9 HISTORY)");
  same("TRUNCATE PARTITION p9", "FALSE");
  same("TRUNCATE PARTITION pn", "TRUE");
  same("TRUNCATE PARTITION ALL", "TRUE");
  follow("ALTER TABLE t PARTITION BY HASH (id) PARTITIONS 3");
  Check(rows("TRUNCATE PARTITION p2").find("END,2)=2") != std::string::npos, "NULL in HASH");
  follow("ALTER TABLE t DROP SYSTEM VERSIONING, REMOVE PARTITIONING");
  Check(!layouts.Find({"app", "t"}), "REMOVE PARTITIONING");
  const auto bare = [](const std::string &query, const std::string &expected) {
    Check(myduck::cdc::WithoutSetStatement(query) == expected, query);
  };
  bare("SET /* x */ STATEMENT a='FOR ''', b=(1), `for`=2 FOR ALTER TABLE t FORCE", " ALTER TABLE t FORCE");
  bare("SET PASSWORD FOR x = 'y'", "SET PASSWORD FOR x = 'y'");
  myduck::cdc::DdlCollations modern;
  modern.utf8 = "utf8mb4";
  const auto alias = PlanDdl("CREATE TABLE t (a TEXT CHARSET utf8 COLLATE utf8_bin)", "app", "app", false, modern);
  Check(alias.utf8_alias && alias.body.find("CHARACTER SET utf8mb4") != std::string::npos, "the alias utf8");
  myduck::cdc::DdlCollations known;
  known.columns = {"id", "b"};
  const auto clauses = PlanDdl("ALTER TABLE t ADD IF NOT EXISTS (c TEXT, B TEXT), MODIFY IF EXISTS c INT DEFAULT (UUID()), "
                               "CHANGE COLUMN IF EXISTS b d TEXT, DROP INDEX IF EXISTS `PRIMARY`, DROP COLUMN IF EXISTS x", "app", "app", false, known);
  Check(clauses.body == " ADD COLUMN IF NOT EXISTS `c` TEXT, CHANGE COLUMN IF EXISTS `b` `d` TEXT" && clauses.needs_empty.empty() &&
        clauses.changed.size() == 1 && clauses.conditional, "clauses of missing columns: " + clauses.body);
  Check(PlanDdl("DROP INDEX IF EXISTS `PRIMARY` ON t WAIT 5", "app", "app", false, known).nothing, "no key to drop");
  Check(PlanDdl("ALTER TABLE t DROP INDEX `primary`, ADD KEY (a)", "app", "app").body == " DROP PRIMARY KEY" &&
        PlanDdl("DROP INDEX `PRIMARY` ON t", "app", "app").body == " DROP PRIMARY KEY", "the primary key by its name");
}
void Names()
{
  myduck::cdc::DdlCollations utf8;
  utf8.utf8_names = true;
  const std::string name = "\xd0\x98\xd0\xbc\xd1\x8f";
  const auto good = [&](const std::string &query, const std::string &expected) {
    const auto plan = PlanDdl(query, "app", "app", false, utf8);
    Check(plan.sql == expected, query + " -> " + plan.sql);
    Check(PlanDdl(plan.sql, "app", "app", false, utf8).sql == plan.sql, "canonical: " + query);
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
    utf8.utf8_names = client;
    try { PlanDdl(query, "app", "app", false, utf8); }
    catch (const std::runtime_error &error)
    {
      utf8.utf8_names = true;
      Check(std::string(error.what()).find(reason) != std::string::npos, query + " -> " + error.what());
      return;
    }
    throw std::runtime_error("accepted: " + query);
  };
  bad("ALTER TABLE t ADD `" + name + "` INT", "did not use UTF-8", false);
  bad("ALTER TABLE t ADD " + name + " INT", "did not use UTF-8", false);
  good("ALTER TABLE t ADD `a\\b` INT", "ALTER TABLE `app`.`t` ADD COLUMN `a\\b` INT");
  bad("ALTER TABLE t ADD `a\nb` INT", "the name has a control character");
  bad("ALTER TABLE t ADD `#mdb_row_no` INT", "reserved");
  good("DROP TABLE `" + name + "`", "DROP TABLE `app`.`" + name + "`");
  good("RENAME TABLE `a#b` TO `a.b/c\\d e`", "RENAME TABLE `app`.`a#b` TO `app`.`a.b/c\\d e`");
  bad("DROP TABLE `a\nb`", "has a control character");
  for (const auto &broken : {"\xd0", "\xff", "\xc0\xaf", "\xed\xa0\x80", "\xe0\x80\x80", "\xf0\x9f\x98\x80"})
    bad("ALTER TABLE t ADD `x" + std::string(broken) + "` INT", "unsupported CDC DDL");
  bad("ALTER TABLE t DROP `" + longest + "a`", "unsupported CDC DDL");
  bad("ALTER TABLE t ADD x TEXT DEFAULT '" + name + "'", "did not use UTF-8", false);
  good("ALTER TABLE t ADD x TEXT DEFAULT '" + name + "' COMMENT \"" + name + "\"",
       "ALTER TABLE `app`.`t` ADD COLUMN `x` TEXT DEFAULT '" + name + "' COMMENT '" + name + "'");
}
void Rejected()
{
  const std::vector<std::string> cases = {
      "", " ", ";", "DROP TABLE t;", "DROP TABLE t; DROP DATABASE app", "DROP TABLE t--x", "DROP /*x TABLE t",
      "DROP /*!120000 TABLE */ t", "/*! DROP TABLE t", "/* x */", "DROP TABLE t /*/", "DROP TABLE t /* x */ */",
      "DROP TABLE t / * x */", "-- DROP TABLE t", "DROP /*M!110400 TABLE */ t", "DROP TABLE t\nSELECT 1",
      "DROP TEMPORARY TABLE t", "TRUNCATE TABLE t CASCADE", "RENAME TABLE t TO u, t TO v",
      "RENAME TABLE t TO u, x TO u", "RENAME TABLE t TO t", "RENAME TABLE t TO u, u TO u", "RENAME TABLE t TO u,",
      "RENAME TABLE t TO u, x", "RENAME TABLE t TO u x TO y", "RENAME TABLE t TO u, x TO other.y",
      "RENAME TABLE t TO u, x TO y;", "RENAME TABLE t TO other.u", "RENAME TABLE other.t TO u", "DROP TABLE other.t",
      "DROP TABLE mysql.user", "DROP TABLE information_schema.tables", "DROP TABLE sys.t",
      "DROP TABLE performance_schema.t", "DROP TABLE APP.t", "DROP TABLE app.t.x", "DROP TABLE `t `", "DROP TABLE ``", "DROP TABLE `#mysql50#t`",
      "DROP TABLE `#mysql50#mysql`.user", "DROP TABLE \"t\"", "DROP TABLE `unterminated",
      "DROP TABLE té", "CREATE TEMPORARY TABLE t (x INT)", "CREATE TABLE t AS SELECT 1",
      "CREATE TABLE t (x INT) AS SELECT 1", "CREATE TABLE t ()", "CREATE TABLE t (x INT,)",
      "CREATE TABLE t (x INT) COLLATE=foo()",
      "CREATE TABLE t (x INT DEFAULT 1+1)", "CREATE TABLE t (x TEXT DEFAULT 'unterminated)",
      "CREATE TABLE t (x INT AUTO_INCREMENT AUTO_INCREMENT)", "CREATE TABLE t (x TEXT AUTO_INCREMENT)",
      "CREATE TABLE t (x INT AUTO_INCREMENT DEFAULT 1)",
      "CREATE TABLE t (x INT, y INT AUTO_INCREMENT, z INT AUTO_INCREMENT)", "CREATE TABLE t (x GEOMETRY)",
      "CREATE TABLE t (x INT(-1))", "CREATE TABLE t (x TEXT UNSIGNED)", "CREATE TABLE t (x INT) UNION=(other.t)",
      "ALTER TABLE t DROP PRIMARY", "ALTER TABLE t DROP CHECK c", "CREATE PROCEDURE p() SELECT 1", "CALL p()",
      "SELECT load_file('/tmp/x')", "USE app", "GRANT ALL ON app.* TO x", "SET GLOBAL local_infile=1",
      "INSTALL SONAME 'x'"};
  for (const auto &input : cases) Bad(input);
  for (const auto &db : {"mysql", "MYSQL", "information_schema", "performance_schema", "sys", "", "app "})
    Bad("DROP TABLE t", db, db);
  Bad("DROP TABLE t", "other");
  Bad("DROP TABLE t", "");
  Bad("DROP TABLE t", "APP");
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
      Check(plan.sql.find(selected ? "`app`.`t`" : "`excluded`.`t`") != std::string::npos,
            "qualified SQL: " + query);
      if (selected && plan.operation == "CREATE")
        Check(plan.sql.find("ENGINE=DuckDB") != std::string::npos, "filtered engine");
      const auto again = PlanFilteredDdl(plan.sql, "", selection);
      Check(again.sql == plan.sql && again.operation == plan.operation &&
            again.database == plan.database && again.table == plan.table &&
            again.new_database == plan.new_database && again.new_table == plan.new_table &&
            again.selected == plan.selected, "filtered canonical roundtrip: " + query);
    }
  Check(PlanFilteredDdl("DROP TABLE app.t", "sys", selection).selected, "irrelevant system context");
  Check(PlanFilteredDdl("DROP TABLE app.t", "bad ", selection).selected, "irrelevant invalid context");
  Check(PlanFilteredDdl("DROP TABLE app.t", "", selection).selected, "no qualified context");
  Check(PlanFilteredDdl("DROP TABLE t", "app", selection).selected, "unqualified selected context");
  Check(!PlanFilteredDdl("DROP TABLE t", "excluded", selection).selected, "unqualified excluded context");
  Check(PlanFilteredDdl("DROP TABLE other.t", "app", selection).selected, "second database same name");
  Check(!PlanFilteredDdl("DROP TABLE third.t", "app", selection).selected, "third database same name");
  Check(PlanFilteredDdl("DROP TABLE whole.anything", "", selection).selected, "schema wildcard");
  FilteredBad("DROP TABLE t", selection, "");
  for (const char *query : {"DROP TABLE t", "TRUNCATE TABLE mysql.x", "CREATE OR REPLACE TABLE mysql.x (a GEOMETRY)", "ALTER TABLE t ADD x INT"})
    Check(!PlanFilteredDdl(query, "sys", selection).selected, query);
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
  const auto created = PlanFilteredDdl("CREATE DATABASE IF NOT EXISTS whole DEFAULT CHARACTER SET latin1 COMMENT 'x'", "", selection);
  Check(created.operation == "CREATE DATABASE" && created.selected && created.collation == "latin1_swedish_ci", "CREATE DATABASE");
  const auto gone = PlanFilteredDdl("DROP SCHEMA `whole`", "", selection);
  Check(gone.selected && gone.DropsDatabase() && gone.Drops({"whole", "x"}, false) && !gone.Drops({"app", "x"}, false), "DROP DATABASE");
  Check(!PlanFilteredDdl("DROP DATABASE excluded", "", selection).selected &&
        PlanFilteredDdl("ALTER DATABASE CHARACTER SET utf8mb4 COLLATE utf8mb4_bin", "app", selection).database == "app", "ALTER DATABASE");
  const std::vector<std::string> unsupported = {
      "UPDATE excluded.t SET x=1", "ALTER TABLE excluded.t EXCHANGE PARTITION p WITH TABLE app.t", "CALL p()",
      "DROP DATABASE mysql", "DROP TABLE excluded.t.x"};
  for (const auto &query : unsupported) FilteredBad(query, selection);
  for (const std::string &query : std::vector<std::string>{
           "CREATE TABLE excluded.t AS SELECT 1", "CREATE TABLE excluded.t (x INT) AS SELECT 1 FROM a WHERE b % 2",
           "CREATE TABLE excluded.t LIKE app.t", "CREATE TABLE excluded.t (x POINT NOT NULL, SPATIAL KEY(x))",
           "ALTER TABLE excluded.t ADD x JSON", "ALTER TABLE excluded.t RENAME TO elsewhere.t",
           "ALTER TABLE excluded.t MODIFY x POINT, DROP PARTITION p", "ALTER TABLE excluded.t RENAME COLUMN a TO b",
           "ALTER TABLE excluded.t EXCHANGE PARTITION p WITH TABLE elsewhere.t", "ALTER IGNORE TABLE excluded.t ADD UNIQUE(a)",
           "CREATE OR REPLACE TABLE excluded.t (x INT) WITH SYSTEM VERSIONING", "DROP TABLE excluded.t CASCADE"})
    Check(!PlanFilteredDdl(query, "app", selection).selected, "excluded: " + query);
  FilteredBad("ALTER TABLE excluded.t ADD x JSON, RENAME TO app.next", selection, "", "crosses table selection boundary");
  FilteredBad("ALTER TABLE excluded.t WAIT 5 RENAME TO app.next", selection, "", "crosses table selection boundary");
  FilteredBad("ALTER TABLE app.t RENAME TO excluded.t", selection, "", "crosses table selection boundary");
  const auto several = PlanFilteredDdl("DROP TABLE excluded.t, app.t, x.y, app.next", "", selection);
  Check(several.selected && several.sql == "DROP TABLE `app`.`t`, `app`.`next`" && several.table == "t" &&
        several.dropped.size() == 4 && several.journal == "DROP TABLE `excluded`.`t`, `app`.`t`, `x`.`y`, `app`.`next`",
        "a DROP of several tables");
  for (const auto &suffix : {";", "; DROP TABLE app.t", " --comment", " /*! comment */", " /*M! comment */", " SELECT 1"})
    FilteredBad(std::string("DROP TABLE excluded.t") + suffix, selection);
}
using Moves = std::vector<std::pair<size_t, size_t>>;
std::string SwapNames(const myduck::cdc::DdlPlan &plan)
{
  std::string out;
  for (const auto &table : plan.swap_tables) out += table.database + "." + table.table + " ";
  return out;
}
void Swaps()
{
  auto plan = PlanDdl("RENAME TABLE t TO t_old, r TO t, t_old TO app.r", "app", "app");
  Check(plan.sql == "RENAME TABLE `app`.`t` TO `app`.`t_old`, `app`.`r` TO `app`.`t`, "
        "`app`.`t_old` TO `app`.`r`", plan.sql);
  Check(plan.operation == "RENAME" && plan.selected, "swap metadata");
  Check(SwapNames(plan) == "app.t app.t_old app.r ", SwapNames(plan));
  Check(plan.swap_moves == Moves{{0, 1}, {2, 0}, {1, 2}}, "swap moves");
  Check(PlanDdl(plan.sql, "", "app").sql == plan.sql, "swap canonical roundtrip");
  Check(PlanDdl("RENAME TABLE t TO u", "app", "app").swap_moves.empty(), "single rename is not a swap");
  Check(PlanDdl("RENAME TABLE t TO u, x TO y", "app", "app").swap_moves == Moves{{0, 1}, {2, 3}},
        "independent renames");

  const TableSelection selection("app.t,app.r,app.next,other.t", 0);
  plan = PlanFilteredDdl("RENAME TABLE t TO tmp, r TO t, tmp TO r", "app", selection);
  Check(plan.selected && plan.swap_moves.size() == 3, "swap through an excluded temporary name");
  Check(PlanFilteredDdl(plan.sql, "", selection).sql == plan.sql, "filtered swap roundtrip");
  plan = PlanFilteredDdl("RENAME TABLE excluded.t TO elsewhere.t, app.t TO app.next", "", selection);
  Check(plan.selected && plan.sql == "RENAME TABLE `app`.`t` TO `app`.`next`" && plan.table == "t" &&
        plan.new_table == "next" && plan.swap_moves.empty(), "mixed rename keeps the selected pair");
  plan = PlanFilteredDdl("RENAME TABLE x.a TO x.b, app.t TO app.tmp, x.c TO x.a, app.r TO app.t, "
                         "app.tmp TO app.r", "", selection);
  Check(plan.selected && SwapNames(plan) == "app.t app.tmp app.r ", "mixed swap");
  plan = PlanFilteredDdl("RENAME TABLE x.a TO x.b, x.c TO y.a", "", selection);
  Check(!plan.selected && plan.swap_moves.empty() && plan.table == "a", "excluded swap");
  FilteredBad("RENAME TABLE t TO tmp, r TO t", selection, "app", "crosses table selection boundary");
  FilteredBad("RENAME TABLE t TO r, x TO t", selection, "app", "crosses table selection boundary");
  FilteredBad("RENAME TABLE app.t TO other.tmp, app.r TO app.t, other.tmp TO app.r", selection, "",
              "cross-schema");
  plan = PlanDdl("RENAME TABLE T TO Tmp, r TO t, TMP TO APP.R", "app", "app", true);
  Check(plan.swap_moves == Moves{{0, 1}, {2, 0}, {1, 2}} && plan.sql ==
        "RENAME TABLE `app`.`T` TO `app`.`Tmp`, `app`.`r` TO `app`.`t`, `app`.`TMP` TO `APP`.`R`", plan.sql);
  Check(PlanDdl(plan.journal, "", "app", true).journal == plan.journal, "folded swap roundtrip");
  Check(PlanDdl("DROP TABLE APP.T", "", "app", true).table == "T", "folded database name");
  bool other = false;
  try { PlanDdl("DROP TABLE other.t", "", "app", true); } catch (const std::runtime_error &) { other = true; }
  Check(other, "another database with folded names");
  const myduck::cdc::DdlCollations collations{"utf8mb4_bin", "utf8mb4_danish_ci"};
  const auto source = [&](const std::string &query) { return PlanDdl(query, "app", "app", false, collations).sql; };
  plan = PlanDdl("CREATE TABLE t (id INT, v VARCHAR(5)) DEFAULT CHARSET=utf8mb4", "app", "app");
  Check(plan.text && plan.needs_utf8mb4 && !plan.needs_table, "text with a character set");
  Check(source("CREATE TABLE t (id INT) DEFAULT CHARSET=utf8mb4") == "CREATE TABLE `app`.`t` (`id` INT) ENGINE=DuckDB "
        "DEFAULT CHARSET=utf8mb4 COLLATE=`utf8mb4_danish_ci`", "default collation of utf8mb4");
  plan = PlanDdl("CREATE TABLE t (id INT, v VARBINARY(5), b BLOB)", "app", "app");
  Check(!plan.text && !plan.needs_utf8mb4 && plan.needs_table, "no text columns");
  Check(source("CREATE TABLE t (id INT)") == "CREATE TABLE `app`.`t` (`id` INT) ENGINE=DuckDB COLLATE=`utf8mb4_bin`",
        "default collation of the database");
  Check(source("CREATE TABLE t (id INT) COLLATE=utf8mb4_unicode_ci") ==
        PlanDdl("CREATE TABLE t (id INT) COLLATE=utf8mb4_unicode_ci", "app", "app").sql, "explicit collation");
  Check(source("CREATE TABLE t (id INT) CHARACTER SET utf8mb4 DEFAULT COLLATE = utf8mb4_bin") ==
        "CREATE TABLE `app`.`t` (`id` INT) ENGINE=DuckDB DEFAULT CHARSET=utf8mb4 COLLATE=`utf8mb4_bin`",
        "other ways to write the character set");
  plan = PlanDdl("CREATE TABLE t (id INT, v TEXT CHARACTER SET utf8mb4 COLLATE utf8mb4_bin NOT NULL, "
                 "w CHAR(3) COLLATE utf8mb4_bin)", "app", "app");
  Check(!plan.text && !plan.needs_utf8mb4 && plan.needs_table, "columns with their own collation");
  plan = PlanDdl("ALTER TABLE t ADD x VARCHAR(5) CHARSET utf8mb4 DEFAULT 'a'", "app", "app");
  Check(!plan.text && plan.needs_utf8mb4 && !plan.needs_table, "column with its own character set");
  Check(source("ALTER TABLE t ADD x VARCHAR(5) CHARSET utf8mb4 DEFAULT 'a'") == "ALTER TABLE `app`.`t` ADD COLUMN `x` "
        "VARCHAR(5) CHARACTER SET utf8mb4 COLLATE `utf8mb4_danish_ci` DEFAULT 'a'", "its default collation");
  Check(PlanDdl(source("ALTER TABLE t ADD x TEXT CHARSET utf8mb4"), "app", "app").sql ==
        source("ALTER TABLE t ADD x TEXT CHARSET utf8mb4"), "collation roundtrip");
  Bad("CREATE TABLE t (id INT) DEFAULT");
  Bad("CREATE TABLE t (id INT CHARSET utf8mb4)");
  Check(PlanDdl("ALTER TABLE t ADD x MEDIUMTEXT", "app", "app").text, "text column added");
  plan = PlanDdl("CREATE TABLE t (id INT)", "app", "app");
  Check(plan.sql == "CREATE TABLE `app`.`t`" + plan.body &&
        PlanDdl("ALTER TABLE t DROP COLUMN x", "app", "app").body == " DROP COLUMN `x`", "statement body");
  const TableSelection folded("App.T,App.R", 1);
  plan = PlanFilteredDdl("RENAME TABLE T TO Tmp, r TO t, TMP TO R", "APP", folded);
  Check(plan.selected && plan.swap_moves == Moves{{0, 1}, {2, 0}, {1, 2}}, "folded swap");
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
    if (!byte || byte > 127)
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
                       const std::vector<std::string> &indexes = {}) {
    const auto found = myduck::cdc::SkipDdl(query, "app");
    Check(found.has_value(), "not skipped: " + query);
    Check(found->what == what && found->changes_queries == queries && found->dropped_indexes == indexes,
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
  skip("CREATE OR REPLACE ALGORITHM=MERGE DEFINER=`a``b`@`%` SQL SECURITY INVOKER VIEW shop.v (`\xc3\xa9`) AS SELECT 1",
       "CREATE VIEW shop.v", true);
  skip("/*!50001 CREATE ALGORITHM=UNDEFINED */ /*!50013 DEFINER=root@localhost SQL SECURITY DEFINER */ "
       "/*!50001 VIEW `v` AS select 1 */", "CREATE VIEW app.v", true);
  skip("ALTER VIEW v AS SELECT 1", "ALTER VIEW app.v", true);
  skip("DROP VIEW IF EXISTS v, w", "DROP VIEW app.v", true);
  skip("CREATE DEFINER=root@my-host.example TRIGGER tr AFTER INSERT ON t FOR EACH ROW DELETE FROM u", "CREATE TRIGGER app.tr");
  skip("CREATE DEFINER=CURRENT_USER() PROCEDURE p() DROP TABLE t", "CREATE PROCEDURE app.p", true);
  skip("CREATE OR REPLACE AGGREGATE FUNCTION f(x INT) RETURNS INT RETURN 1", "CREATE FUNCTION app.f", true);
  skip("CREATE PACKAGE BODY shop.pb AS END", "CREATE PACKAGE BODY shop.pb", true);
  skip("ALTER EVENT e DISABLE", "ALTER EVENT app.e");
  skip("DROP TRIGGER shop.tr", "DROP TRIGGER shop.tr");
  skip("CREATE INDEX i USING BTREE ON t (a(5), b DESC) COMMENT 'x'", "CREATE INDEX i ON app.t");
  skip("CREATE UNIQUE INDEX IF NOT EXISTS i ON shop.t (a)", "CREATE INDEX i ON shop.t");
  skip("CREATE OR REPLACE UNIQUE INDEX i ON t (a)", "CREATE INDEX i ON app.t", false, {"i"});
  skip("DROP INDEX `i x` ON t", "DROP INDEX i x ON app.t", false, {"i x"});
  skip("ALTER TABLE t ADD INDEX (a, b(3)) COMMENT 'a, b', ADD UNIQUE KEY u (c), ADD FULLTEXT f (d), "
       "ADD CONSTRAINT c UNIQUE (e), ADD CONSTRAINT UNIQUE (g) USING HASH KEY_BLOCK_SIZE=4 NOT IGNORED, "
       "ADD INDEX IF NOT EXISTS z USING BTREE (a DESC), ADD FULLTEXT KEY y (d) WITH PARSER n, ADD VECTOR INDEX (e) M=8 DISTANCE=cosine, DROP INDEX i, DROP KEY IF EXISTS `k`",
       "ALTER TABLE app.t" + options, false, {"i", "k"});
  skip("ALTER ONLINE TABLE IF EXISTS shop.t WAIT 5 RENAME INDEX a TO b, ALTER INDEX b NOT IGNORED, ALGORITHM=INPLACE, "
       "LOCK=NONE", "ALTER TABLE shop.t" + options, false, {"a"});
  skip("ALTER TABLE t COMMENT='x' AUTO_INCREMENT=5, ENGINE = InnoDB, FORCE, DISABLE KEYS", "ALTER TABLE app.t" + options);
  const std::string name = "\xd0\xb8\xd0\xbc\xd1\x8f";
  for (const std::string &query : std::vector<std::string>{"ALTER TABLE t ADD INDEX `" + name + "` (`" + name + "`) COMMENT '" + name + "'",
                                  "ALTER TABLE t ADD UNIQUE " + name + " (" + name + "), DROP KEY `" + name + "`",
                                  "CREATE INDEX " + name + " ON t (a)", "DROP VIEW `" + name + "`"})
  {
    Check(!myduck::cdc::SkipDdl(query, "app"), "skipped without UTF-8: " + query);
    Check(myduck::cdc::SkipDdl(query, "app", true).has_value(), "not skipped: " + query);
  }
  for (const std::string &query : std::vector<std::string>{"ALTER TABLE t ADD " + name + " INT", "ALTER TABLE t ADD INDEX (" + name + "), DROP " + name,
                                  "ALTER TABLE t ADD INDEX (" + name + ") " + name, "CREATE TABLE " + name + " (a INT)"})
    Check(!myduck::cdc::SkipDdl(query, "app", true), "skipped: " + query);
  for (const auto &query : {
           "", "CREATE", "CREATE TABLE view (x INT)", "CREATE TABLE t AS SELECT 1", "CREATE OR REPLACE TABLE t (x INT)",
           "DROP TABLE t", "DROP TABLE view", "TRUNCATE TABLE t", "RENAME TABLE user TO u", "CREATE DATABASE d",
           "DROP DATABASE d", "ALTER DATABASE d CHARACTER SET latin1", "SET x = 1",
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
           "ALTER TABLE t ADD INDEX i (a) PARTITION BY HASH (a)", "ALTER TABLE t REMOVE PARTITIONING",
           "ALTER TABLE t ADD INDEX i (a", "ALTER TABLE t ADD INDEX i (a))", "ALTER TABLE t ADD INDEX i (a);DROP TABLE t",
           "ALTER TABLE t ENGINE=MyISAM", "ALTER TABLE t COMMENT='x' DEFAULT CHARSET=latin1", "ALTER TABLE t COMMENT='a\\'b'",
           "ALTER TABLE t CONVERT TO CHARACTER SET latin1", "ALTER TABLE t RENAME TO u", "ALTER TABLE t RENAME u",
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
    Extended();
    Clauses();
    Charsets();
    Following();
    PartitionRows();
    Names();
    Filtered();
    Swaps();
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
