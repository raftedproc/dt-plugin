#include "duckdb.hpp"
#include <chrono>
#include <cstdio>
#include <algorithm>
#include <filesystem>
using namespace duckdb;
int main(int argc,char**argv){
  std::string path="/tmp/opencode/walb/t.db"; std::filesystem::remove(path); std::filesystem::remove(path+".wal");
  DuckDB db(path); Connection con(db);
  con.Query("SET checkpoint_threshold='64GB'"); con.Query("SET threads=8");
  con.Query("CREATE TABLE t(id BIGINT PRIMARY KEY, k INT, c VARCHAR)");
  con.Query("INSERT INTO t SELECT i, i%1000, repeat('x',50) FROM range(1,10000001) r(i)");
  con.Query("CHECKPOINT");
  std::vector<double> cs, ws;
  for(int f=0;f<8;f++){
    con.Query("BEGIN");
    auto r=con.Query("DELETE FROM t WHERE id IN (SELECT DISTINCT (hash(x,"+std::to_string(f)+",31337)%10000000+1) FROM range(23000) r(x))");
    auto w0=std::filesystem::exists(path+".wal")?std::filesystem::file_size(path+".wal"):0;
    auto a=std::chrono::steady_clock::now(); auto c=con.Query("COMMIT"); auto b=std::chrono::steady_clock::now();
    if(c->HasError()) printf("err %s\n",c->GetError().c_str());
    auto w1=std::filesystem::exists(path+".wal")?std::filesystem::file_size(path+".wal"):0;
    cs.push_back(std::chrono::duration<double,std::milli>(b-a).count()); ws.push_back((w1-w0)/1e3);
  }
  std::sort(cs.begin()+2,cs.end());
  auto c2=cs; printf("commit ms:"); for(int i=2;i<8;i++) printf(" %.2f",cs[i]); printf("\nwal KB last: %.1f\n",ws.back());
  auto cnt=con.Query("SELECT count(*) FROM t"); printf("rows %s\n",cnt->Fetch()->GetValue(0,0).ToString().c_str());
}
