# Separating the DT plugin from the DuckDB storage engine

Agreed on: 2026-11-29. Starting branch: `repl`, baseline commit: `683be0462e8`.

**Status: the separation is implemented; the local acceptance of the split stage recorded below passed on MariaDB/SDK 13.2.2 for DEB, RPM and TGZ.** It predates the later ABI 5/STABLE changes and is not a fresh package pass of the current tree. Still open: the full SDK/OS CI matrix, a separate comparable performance comparison and a migration test for old persistent plugin registrations. The agreed decisions are kept below and the checked stages are marked; this is not production certification.

### Current implementation and recorded results of the split stage

- The shared version (now `2.0.1-3`) is taken from `VERSIONS`. The root engine `ha_duckdb.so` no longer contains the plugin's descriptor/implementation or Connector/C linkage. A separate `cmake -S cdc -B build-cdc && cmake --build build-cdc -j 4` builds `duckdb_cdc.so` without DuckDB backend/runtime dependencies.
- `cmake --build build` builds only the engine, not DT. The root option `DUCKDB_CDC=ON` by default applies **only to packaging**: the native root CPack post-build hook independently builds and packages DT into the same output directory for CI. `-DDUCKDB_CDC=OFF` gives engine-only packaging. Child staging uses a separate `CPACK_TOPLEVEL_TAG` so it does not delete the parent CPack's intermediate files.
- By default `build.sh` orchestrates both projects independently (`build` and `build-cdc`, or `<build-dir>-cdc`); `--cdc OFF` or the environment `DUCKDB_CDC=OFF` leaves only the engine. The script turns off the root CPack hook because it packages both projects itself, without a duplicate DT package.
- Native DEB/RPM dependencies require the exact version of the engine package with the SDK version; TGZ contains the installed pair manifest `duckdb-cdc-pair.txt`. Neither package loads DT by default: DT ships `duckdb-cdc.cnf.example`, not an active config. The protected operator config must explicitly contain `plugin-load-add=DUCKDB_CDC=duckdb_cdc.so`; the runtime stays OFF.
- `duckdb_plugin_api.h` defines the current C ABI **10** (`DUCKDB_PLUGIN_API_VERSION=10U`, tag `;duckdb-api=10`), including checkpoint timer integration and the stage report (flush/merge counters and timers for the plugin). Before casting the extended `info`, the exact metadata `PLUGIN_VERSION DUCKDB_PLUGIN_API_TAG` is checked, then the native interface, ABI/struct size and the required functions. The historical structure names `duckdb_engine_api_v1`/`duckdb_cdc_api_v1` do not mean ABI 1. The API includes catalog/readiness, background checkpoint/compaction, staged apply and native decode; all DuckDB objects belong to the engine. A caller-owned bounded buffer keeps the old length-prefixed N/V snapshot serialization.
- The engine and plugin descriptors are declared STABLE; the packaged `duckdb.cnf` does not set `plugin-maturity` and does not relax the server policy. The operator config examples use `stable`. `cdc_package_smoke.py` explicitly chooses the `stable` policy and checks STABLE descriptors in the `engine`/`cdc` phases. The historical package counts below are not a fresh acceptance of the current ABI 10/STABLE pair.
- `cdc/CMakeLists.txt` reads `DUCKDB_PLUGIN_API_VERSION` from the shared header and writes it to `duckdb-cdc-pair.txt` (now `api=10`); changing the header automatically regenerates the manifest. The runtime independently checks version/tag and ABI in the plugin info. Old artifacts with an earlier ABI need a rebuild; the manifest does not replace runtime compatibility checks.
- `quack_pre_shutdown()` (`ha_duckdb_quack.cc`) keeps the Quack stop and calls the root `duckdb_stop_cdc()` (`duckdb_plugin_api.cc`): a temporary plugin-manager pin holds the DT `info` during StopAndJoin. DT deinit has a serialized stop/join fallback; engine init also rejects incompatible DT metadata. A restart-only lifecycle without FORCE_PLUS_PERMANENT is supported. A failed lookup by itself does not prove a join; arbitrary hot unload stays outside the contract.
- Added `cdc_api_integration.py` with the test-only root targets `cdc_api_probe`, `cdc_api_legacy_engine`, `cdc_api_bad_engine` (`EXCLUDE_FROM_ALL`): buffer bounds, golden bytes, missing engine, old info, bad ABI and pair recovery. The shared fixture takes `CDC_TEST_PLUGIN` and the optional `CDC_TEST_CDC_PLUGIN`, creating an owned `ROOT/plugins` with symlinks to both modules. Commands are in the [Python tests description](dt-python-tests.md).
- Six archives were built: two packages (engine and DT) in each format DEB/RPM/TGZ; the exact DEB and RPM engine dependencies were checked. RPM tools were extracted only into `/tmp` and not installed on the host. Smoke of the extracted pairs: DEB **95**, RPM **95**, TGZ **95**; engine-only **34**. RPM generation/payload were checked on this Ubuntu SDK host, not as native RHEL runtime certification.
- Fresh functional/fault campaign: **876 assertions**, native API **48** (golden bytes/buffer bounds/legacy metadata/bad ABI/missing engine), repeated GDB barrier **23**; standalone targets **9**, Python **19+10+8**, API validation under ASan/UBSan pass. The difference from the historical 875 is polling assertions in the batch-ready test, not new claimed semantics.
- The planned move from bundled 2.0.1 to split 2.0.2 after a full drain was checked without reset/reload in two fresh fixtures: legacy **23**, filtered **40** checks. Data, checkpoint/source coordinates and filter/spool identity were kept; new transactions after the move are applied exactly once. These tests used named-load configs; persistent `mysql.plugin` migration needs a separate check.
- Root CPack without a staging override actually produced both TGZs and both RPMs; the host `/etc/mysql/mariadb.conf.d/duckdb.cnf` kept its original hash. SDK 11.4/12.3 and GitHub CI were not run locally.
- Both CMake entry points now force `CPACK_SET_DESTDIR=ON` before the SDK. The incident with the old cached OFF in stage 0 is history, not the current default; old generated configs need a reconfigure or an explicit `-D CPACK_SET_DESTDIR=ON`. The fixed staging does not require changing the host `/etc`.

## 1. Goal and scope

Move DT out of `ha_duckdb.so` into a separate `duckdb_cdc.so` and a separate package. Keep both plugins in one repository and in one `mariadbd` process, without patching the MariaDB server.

```text
MariaDB source
    ↓ asynchronous source log protocol
 duckdb_cdc.so
    reader → durable spool → ordered applier
                                  ↓ local SQL / BINLOG
 ha_duckdb.so
    DeltaAppender → the single DuckDB instance
```

What is separated is delivery and the code dependency between the modules. DT stays DuckDB-specific: a universal sink, an external daemon, additional writers and a change of the ingest protocol are not part of this stage.

## 2. Agreed decisions

| Area | Decision |
|---|---|
| Binary modules | `ha_duckdb.so` and a separate `duckdb_cdc.so` |
| Delivery | Separate engine and DT packages |
| Repository | Shared |
| Build | Two CMake entry points/build directories, shared version and API header |
| MariaDB server | Ordinary server, no patch |
| SDK | Each module is built for the matching MariaDB SDK/server; the C API does not remove this requirement |
| Package formats | DEB, RPM and TGZ for both plugins |
| Versions | Exact match of the agreed engine/DT pair and the target SDK |
| Inter-module contract | Narrow versioned C API, no STL/DuckDB objects or exceptions across the `.so` boundary |
| Engine API publication | Extended plugin-owned `info` that keeps the native MariaDB prefix |
| Catalog snapshot | Obtained through the engine API; the engine creates and closes the DuckDB connection |
| Result memory | Caller-owned buffer: DT allocates and frees it; the engine reports required size/buffer-too-small |
| Early shutdown | The engine looks up `DUCKDB_CDC` by name through the plugin manager, holds a temporary reference and calls a separate StopAndJoin interface |
| Lifetime dependency | The one-way DT → engine pin is kept; there is no permanent reverse reference |
| No engine/API | DT load error before workers start |
| Engine found but still in init | Wait for readiness without SQL/catalog calls |
| DT package installation | Only the `.so` and an inactive config example, no auto-load |
| Runtime default | OFF |
| Replacing/removing modules | Only maintenance with a MariaDB restart |
| Ban on hot UNINSTALL | Only a documented order; FORCE_PLUS_PERMANENT is not introduced |
| Long shutdown | Safe join with diagnostics, no promise of a hard deadline |
| Planned move | Full drain and an empty DDL journal |
| Stream state | The spool, checkpoint/filter binding and journal snapshot formats are kept |
| Config migration | Manual maintenance procedure; the package does not edit credentials/config automatically |

Hot UNINSTALL/replacement outside the agreed order is not technically forbidden by the server policy, but it is not part of the supported contract of the first version.

## 3. What must not change during the separation

- The MariaDB async source log reader, durable group fsync and keeping whole source transactions.
- One ordered applier and atomic commit of the selected data together with the checkpoint through local SQL/BINLOG.
- Filtering, the DDL whitelist/barrier/journal and fail-closed behavior.
- The names `DUCKDB_CDC`, `duckdb_cdc_*`, `Duckdb_cdc_*`, `_duckdb_cdc` and the current maturity policy.
- TLS with certificate verification, `mysql_native_password`, ROW/FULL/CRC32 and the existing format limitations.
- Exclusive ownership of the DuckDB instance/file/connection objects by the engine.

Do not link `duckdb_runtime` into the second module to get access to the manager: that is not an acceptable replacement for the API. DT must not create its own DuckDB instance or open `duckdb.db` by itself.

## 4. Historical dependencies before the split and lifecycle limitations

The following six items describe the bundled baseline before the separation, not the current build structure:

- `CMakeLists.txt` adds `cdc/*.cc`, the reader OBJECT target and the private Connector/C archive to the engine target.
- The DT descriptor is in `maria_declare_plugin` in `ha_duckdb.cc`.
- `ServerReady()` in `cdc/plugin.cc` calls `DuckdbManager::IsInitialized()`.
- `Applier::Impl::Snapshot()` in `cdc/applier.cc` calls `DuckdbManager::CreateConnection()` and checks the DuckDB catalog independently of the MariaDB catalog.
- `quack_pre_shutdown()` in `ha_duckdb_quack.cc` and `duckdb_deinit_func()` in `ha_duckdb.cc` directly call `cdc::Shutdown()` from `cdc/plugin.cc`.
- `Init()` in `cdc/plugin.cc` gets an engine plugin reference; `Deinit()` releases it after stop/join.

Checked against the installed MariaDB 13.2.2 and its sources:

- Daemon plugins are initialized before storage engines. Having a descriptor/reference does not mean the engine is ready.
- Local SQL-service THDs are not part of the usual wait for client connections to close. A late daemon deinit does not replace an early stop/join.
- `plugin_lock_by_name` takes several states into account; a successful lookup is not the same as READY, and a failed one does not prove a completed stop.
- The server opens a plugin with `RTLD_NOW`, without `RTLD_GLOBAL`; you cannot rely on `dlsym(RTLD_DEFAULT)` for a sibling module.
- With the installed external SDK, a second `MARIADB_ADD_PLUGIN()` in one project is forbidden. That is why separate CMake projects were chosen.
- `return 1` from engine deinit does not create a repeated phase of deferred deinit; it cannot be used as a mechanism for unload order.

The corresponding lifecycle/API assumptions must be checked again for the SDK matrix 11.4/12.3/13.2; do not carry over the details of one server release blindly.

## 5. Requirements for the new API and lifecycle

The agreed interface responsibilities are kept below; the current C structures `duckdb_engine_api_v1`/`duckdb_cdc_api_v1` are defined in `duckdb_plugin_api.h`, the engine implementation is in `duckdb_plugin_api.cc`, DT negotiation/readiness in `cdc/plugin.cc`, and snapshot retrieval in `cdc/applier.cc`.

### Engine → DT: stopping

The engine gets a temporary reference by the name `DUCKDB_CDC`, checks compatibility of the extended daemon `info` and calls a separate StopAndJoin operation. The reference is held until it returns. Another plugin's deinit is never called directly.

StopAndJoin must be idempotent and safe under concurrent access with DT's own deinit. Atomic flags by themselves do not serialize `std::thread::join()`.

The early shutdown point belongs to the engine lifecycle, not to the presence of Quack or DT code. The existing correct Quack stop order is kept. The late DT deinit stays a fallback, but not the main guarantee that no SQL runs after teardown.

The absence of DT, startup failure, READY/DELETED/DYING and failure to get a reference must be handled explicitly. A failed lookup must not be silently taken as proof that no live worker exists.

**Blocking gate:** prove that the chosen name-lookup mechanism is safe in the supported restart-only lifecycle. If the check finds an unresolvable race within the agreed limitations, stop the stage and go back to choosing the mechanism, rather than removing the early stop or replacing it with callback registration on your own.

### DT → engine: readiness and catalog

The engine API provides readiness and limited retrieval of a DuckDB catalog snapshot. All DuckDB C++ objects are created, used and destroyed inside the engine; DT receives only copyable data.

Access to the API and readiness to run catalog operations are separate states. API negotiation must take daemon-first startup into account and not require SQL/catalog calls before the engine/server is ready.

Before reading the extended structure, the presence of the API must be checked using safely accessible version/capability metadata. Then check the API version, struct size and the required capabilities. Do not read new fields beyond the old short `info` hoping to find a version/size there.

The buffer has explicit capacity/length and required size; buffer-too-small and the other errors are represented by C-compatible results. Overflows, freeing someone else's memory and exceptions across the ABI boundary are not allowed.

The independent check of the MariaDB/DuckDB catalogs is kept. The byte representation of the snapshot stored in the journal must match the current one; a new transport does not mean a new persisted format.

## 6. Implementation stages

Originally the plan called for a check and a stop after each stage. Later a full implementation of the split into two packages was agreed; the following checklists/criteria are kept for the final acceptance, not as a claim that the code is not written yet. The performance load is not run automatically together with the functional tests.

### Stage 0. Reproducible baseline

- [x] Check the tracked/untracked DT helpers and the needed imports from a clean checkout.
- [x] Add the needed sources/tests to the repo as agreed, excluding build artifacts.
- [x] Record the current build, functional/fault and package checks.

In baseline `683be0462e8` some Python helpers/tests stayed untracked, although the tracked benchmark imports `cdc_benchmark_stats.py`. Release gates must not be built on local files that happen to be present.

**Acceptance:** a clean checkout contains all needed imports/fixtures; the build and the corresponding tests are reproducible.

#### Result of stage 0, 2026-11-29

**Historical bundled baseline before the split; not results of the current implementation.**

- Nine previously untracked DT helpers/tests and this plan were added to the index; no build artifacts were added. No commit/push was done.
- The original index export reproduced `ModuleNotFoundError: cdc_benchmark_stats`; the new export contains all local imports. Checked code/test snapshot: tree `617a719d99f8351d08d5779a649bc5895339aa6e`. Later documentation changes do not change this checked code.
- The shared fixture `cdc_plugin_integration.py` now chooses the checkout-relative `build/ha_duckdb.so` or an explicit `CDC_TEST_PLUGIN`; the tests do not use a hidden absolute path to the original worktree.
- The old package smoke reproduced an error expecting EXPERIMENTAL with an actual GAMMA descriptor. Only the test was fixed: both phases, without DT and with DT explicitly loaded, are checked under the GAMMA policy; the production descriptor/policy were not changed.
- On the installed MariaDB/SDK 13.2.2 an incremental CMake build of the bundled plugin and eight unit targets passed. A full clean rebuild of the DuckDB backend was not done: the existing third-party build cache was used.
- All eight standalone DT unit targets were compiled again from the index export and run. Python tests: stats **19**, reuse **7**, source-head **8**. Functional/fault integration: **875** assertions; package smoke: **86** assertions. Spool/group tests also passed Clang ASan/UBSan without diagnostics.
- Integration tests ran from the index export without the original repo's `PYTHONPATH` and with the module from the extracted TGZ. The SHA256 of the package module matched the freshly verified build module.
- For safe packaging from the current DEB-layout cache, `cpack --config build/CPackConfig.cmake -G TGZ -D CPACK_SET_DESTDIR=ON -B <artifact-directory>` was used. The first run with cached OFF touched `/etc/mysql/mariadb.conf.d/duckdb.cnf`; its hash still matched the repo. The final checked TGZ was built with ON.
- DEB/RPM, other SDKs and the performance workload were not run in stage 0. This is the baseline before the separation, not a check of the new API/separate modules. The planned stop was made before stage 1.

### Stage 1. API contract without splitting the `.so`

- [x] Add a shared versioned C header and safe capability/version negotiation.
- [x] Define the engine readiness/catalog operations and the DT StopAndJoin interface.
- [x] Implement a bounded caller-owned buffer and error handling.
- [x] Check missing/old/incompatible API and startup before the engine is ready.

**Acceptance:** an incompatible pair is rejected before workers start; neither DuckDB objects nor allocator ownership cross the contract boundary.

### Stage 2. Move DT to the API inside the shared library

- [x] Replace the direct readiness call in `ServerReady()` (`cdc/plugin.cc`).
- [x] Move the DuckDB part of `Applier::Impl::Snapshot()` (`cdc/applier.cc`) to the engine API.
- [x] Keep the existing catalog checks and serialization.
- [x] Add golden fixtures for snapshot byte compatibility.

**Acceptance:** DML/DDL/recovery tests and the comparison of the old/new snapshot give the same results without changing the persisted state.

### Stage 3. Replace the direct lifecycle calls

- [x] Introduce a single engine pre-shutdown point that keeps the Quack stop.
- [x] Replace the direct DT calls with lookup/pin/StopAndJoin/release.
- [x] Serialize stop/deinit and closing of SQL connections.
- [x] Check startup failure, absence of DT and plugin states on SDK 13.2.2; the other SDKs stay in the release matrix below.
- [x] Repeat the deterministic GDB check of the early stop.

**Acceptance:** teardown does not pass a live SQL worker; there is no cycle of permanent plugin refs and no access to an unloaded module. Doubtful lookup cases block the stage until resolved instead of being ignored.

### Stage 4. Split the targets and descriptors

- [x] Remove the DT implementation/descriptor/Connector linkage from the engine target.
- [x] Create a separate CMake entry point and descriptor for `duckdb_cdc.so`.
- [x] Keep the private Connector/C PIC archive and symbol isolation in DT.
- [x] Do not include the DuckDB backend/runtime in the DT target.
- [x] Provide an engine-only build/install without DT and its Connector/C dependency.

**Acceptance:** both builds are independent within the shared repo/API header; dependency/symbol checks find no unwanted C++/backend link or leak of Connector symbols.

### Stage 5. Separate packages

- [x] A shared version source for the two CMake projects.
- [x] Exact package dependencies of the agreed pair/SDK.
- [x] DEB/RPM/TGZ for both modules.
- [x] Only an inactive DT config example, runtime OFF; no change of load policy and maturity.
- [x] Package smoke for engine-only, a matching and an incompatible pair.

**Acceptance:** contents, dependencies, install paths and opt-in behavior are checked for the declared formats. Having DEB CI is not presented as a checked RPM/TGZ.

### Stage 6. Manual migration/maintenance procedure

- [x] Fix a source transaction barrier and ensure a full drain, pausing source writes if needed.
- [x] Check that the barrier is reached, buffered/pending are zero and the DDL journal is empty. received=applied alone is not enough.
- [x] Save the config and the checkpoint/source coordinates; do not change the original bootstrap file/position.
- [ ] Separately check the move with old persistent registrations in `mysql.plugin` using the standard maintenance procedure; the instructions are written, but the upgrade fixtures that ran used named load. Do not edit table files by hand.
- [x] Stop the server to install the matching pair.
- [x] Update the named load from `DUCKDB_CDC=ha_duckdb.so` to `DUCKDB_CDC=duckdb_cdc.so`.
- [x] Restart and check that work continues without reset/reload.

The package does not rewrite credentials/config automatically. No compatibility stub with a duplicate DT descriptor is introduced. A planned move with a pending backlog/journal is not part of the first procedure, although the formats are kept and normal crash recovery remains required.

**Acceptance:** old data/checkpoint/spool continue after the full maintenance move; there is no double DT registration and no new writer.

### Stage 7. Release gates

- [x] Engine-only startup; DT package installed but not loaded.
- [x] Missing/incompatible API, daemon-first init, supported restart/shutdown and startup failure.
- [x] C API buffer bounds, error handling and snapshot golden fixtures.
- [x] Spool/transaction/checkpoint/DDL recovery and fail-closed tests.
- [x] GDB stop barrier and the full current fault campaign.
- [x] Package generation/content/smoke DEB/RPM/TGZ on the installed SDK 13.2.2.
- [ ] SDK/OS matrix 11.4/12.3/13.2 and native RPM runtime in CI.
- [ ] Separately agreed performance comparison 32 clients / requested 2000 TPS.

Historical functional baseline: 811 integration assertions, plus spool fault units/ASan/UBSan. Historical fixed batching performance on 80 thousand rows: steady apply about 2002.59 records/s, drain 2.643 s. The original runner summary of this performance run stayed fail because of the old interpretation of sysbench counters; offline revalidation does not mean an automatic pass. These are reference points for comparison, not a check of the current split and not a production/max-capacity gate.

## 7. Extensions not supported in the first stage

- Independent minor releases with a compatibility range instead of an exact pair.
- A separate repo, a universal DT sink or an external process.
- Hot replacement/UNINSTALL as a supported lifecycle.
- Forced unload after a stop timeout.
- A new spool/journal format or automatic migration/reset of state.
- Automatic editing of protected configs/credentials.
- Dropping the double catalog validation to remove a dependency.
- A direct cross-module DuckDB C++ API or a second backend instance.

## 8. Related documents

- [Current implementation and results of the plugin](dt-daemon-plugin-implementation-plan.md).
- [Target setup](dt-target-setup.md).
- [Engine architecture](architecture.md).
