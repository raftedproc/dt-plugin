#include "duckdb.hpp"
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <unistd.h>
using namespace duckdb;
int main(int argc,char**argv){
  std::string path="/tmp/opencode/walb/r.db";
  if(!strcmp(argv[1],"write")){
    std::filesystem::remove(path); std::filesystem::remove(path+".wal");
    DuckDB db(path); Connection con(db);
    con.Query("SET checkpoint_threshold='64GB'");
    con.Query("CREATE TABLE t(id BIGINT PRIMARY KEY, k INT)");
    con.Query("INSERT INTO t SELECT i, i%1000 FROM range(1,3000001) r(i)");
    con.Query("CHECKPOINT");
    con.Query("BEGIN");
    con.Query("DELETE FROM t WHERE id IN (SELECT DISTINCT (hash(x,1,31337)%3000000+1) FROM range(50000) r(x))");
    con.Query("UPDATE t SET k=k+1 WHERE id%7=0");
    con.Query("DELETE FROM t WHERE id%11=0");
    con.Query("INSERT INTO t SELECT i, 5 FROM range(3000001,3000101) r(i)");
    con.Query("DELETE FROM t WHERE id>3000050");
    con.Query("COMMIT");
    con.Query("CREATE TABLE a(id BIGINT, k INT); CREATE TABLE b(id BIGINT, k INT)");
    con.Query("INSERT INTO a SELECT i, i FROM range(1,10001) r(i)");
    con.Query("INSERT INTO b SELECT i, i FROM range(1,10001) r(i)");
    con.Query("CREATE TEMP TABLE tmp AS SELECT i AS id FROM range(1,5001) r(i)");
    con.Query("BEGIN");
    con.Query("DELETE FROM a WHERE id<=2048");
    con.Query("DELETE FROM b WHERE id>2048 AND id<=4096");
    con.Query("DELETE FROM tmp WHERE id<=100");
    con.Query("DELETE FROM a WHERE id>4096 AND id<=6144");
    con.Query("DELETE FROM b WHERE id%2=0");
    con.Query("DELETE FROM a WHERE id>8000");
    con.Query("COMMIT");
    auto c=con.Query("SELECT (SELECT count(*) FROM a)||'/'||(SELECT sum(id) FROM a)||'/'||(SELECT count(*) FROM b)||'/'||(SELECT sum(id) FROM b), sum(k), sum(id) FROM t"); auto ch=c->Fetch();
    printf("%s %s %s\n",ch->GetValue(0,0).ToString().c_str(),ch->GetValue(1,0).ToString().c_str(),ch->GetValue(2,0).ToString().c_str());
    fflush(stdout); _exit(0);
  }
  DuckDB db(path); Connection con(db);
  auto c=con.Query("SELECT (SELECT count(*) FROM a)||'/'||(SELECT sum(id) FROM a)||'/'||(SELECT count(*) FROM b)||'/'||(SELECT sum(id) FROM b), sum(k), sum(id) FROM t"); auto ch=c->Fetch();
  printf("%s %s %s\n",ch->GetValue(0,0).ToString().c_str(),ch->GetValue(1,0).ToString().c_str(),ch->GetValue(2,0).ToString().c_str());
}
