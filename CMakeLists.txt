cmake_minimum_required(VERSION 3.12)
project(duckdb_cdc LANGUAGES C CXX)
SET(CPACK_SET_DESTDIR ON CACHE BOOL "Stage absolute install paths safely" FORCE)
FIND_PACKAGE(mariadb-plugin REQUIRED)
INCLUDE("${CMAKE_CURRENT_SOURCE_DIR}/VERSIONS")
FIND_PACKAGE(duckdb-engine CONFIG REQUIRED)
IF(NOT "${DUCKDB_ENGINE_PLUGIN_VERSION}" STREQUAL "${DUCKDB_PLUGIN_VERSION}")
  MESSAGE(FATAL_ERROR "DuckDB CDC ${DUCKDB_PLUGIN_VERSION} requires the exact engine SDK plugin version; found ${DUCKDB_ENGINE_PLUGIN_VERSION}")
ENDIF()
IF(NOT "${DUCKDB_ENGINE_SERVER_VERSION}" STREQUAL "${SERVER_VERSION}")
  MESSAGE(FATAL_ERROR "DuckDB engine SDK server ${DUCKDB_ENGINE_SERVER_VERSION} does not match MariaDB SDK server ${SERVER_VERSION}")
ENDIF()
STRING(REGEX MATCH "^[0-9]+\\.[0-9]+\\.[0-9]+" DUCKDB_PLUGIN_CMAKE_VERSION "${DUCKDB_PLUGIN_VERSION}")
IF(NOT DUCKDB_PLUGIN_CMAKE_VERSION)
  MESSAGE(FATAL_ERROR "Invalid DuckDB plugin version: ${DUCKDB_PLUGIN_VERSION}")
ENDIF()
INCLUDE(CheckCXXCompilerFlag)
OPTION(DUCKDB_CDC_TEST_HOOKS "Compile test hooks into the CDC engine and plugin" OFF)
IF(DUCKDB_CDC_TEST_HOOKS)
  ADD_DEFINITIONS(-DDUCKDB_CDC_TEST_HOOKS)
ENDIF()

IF(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
  SET(CMAKE_C_FLAGS "${CMAKE_C_FLAGS} -O2")
  SET(CMAKE_CXX_FLAGS "${CMAKE_CXX_FLAGS} -O2")
ENDIF()
INCLUDE("${CMAKE_CURRENT_SOURCE_DIR}/cmake/duckdb_target_setup.cmake")

IF(NOT CMAKE_SYSTEM_NAME STREQUAL "Linux" OR NOT CMAKE_SIZEOF_VOID_P EQUAL 8)
  MESSAGE(FATAL_ERROR "DuckDB CDC requires 64-bit Linux")
ENDIF()
IF(INSTALL_LAYOUT STREQUAL "STANDALONE" AND NOT DEFINED INSTALL_SYSCONF2DIR)
  SET(INSTALL_SYSCONF2DIR "etc/my.cnf.d")
ENDIF()
SET(INSTALL_MYSQLTESTDIR "")

MARIADB_ADD_PLUGIN(duckdb_cdc cdc/plugin.cc cdc/descriptor.cc cdc/applier.cc cdc/thd_memory.cc cdc/server_build.cc cdc/native_stage.cc cdc/events.cc cdc/big_transaction.cc cdc/cascade.cc cdc/spool.cc cdc/ddl.cc cdc/layout.cc cdc/skip_ddl.cc cdc/table_filter.cc
  MODULE_ONLY RECOMPILE_FOR_EMBEDDED
  COMPONENT duckdb-cdc
  AUTHOR "drrtuy,lfedorov"
  VERSION "${DUCKDB_PLUGIN_CMAKE_VERSION}"
  DESCRIPTION "DuckDB CDC daemon for MariaDB"
  CONFIG "${CMAKE_CURRENT_SOURCE_DIR}/cdc/duckdb-cdc.cnf.example")

IF(TARGET duckdb_cdc)
  FIND_PACKAGE(OpenSSL REQUIRED)
  FIND_PACKAGE(ZLIB REQUIRED)
  FIND_PATH(DUCKDB_CDC_CLIENT_INCLUDE_DIR mariadb_rpl.h PATH_SUFFIXES mariadb mysql)
  FIND_LIBRARY(DUCKDB_CDC_CLIENT_ARCHIVE NAMES libmariadb.a libmariadbclient.a)
  IF(NOT DUCKDB_CDC_CLIENT_INCLUDE_DIR OR NOT DUCKDB_CDC_CLIENT_ARCHIVE)
    MESSAGE(FATAL_ERROR "DuckDB CDC requires Connector/C headers and its PIC OpenSSL static archive (libmariadb-dev / MariaDB-devel)")
  ENDIF()
  INCLUDE(CMakePushCheckState)
  INCLUDE(CheckCXXSourceCompiles)
  CMAKE_PUSH_CHECK_STATE(RESET)
  SET(CMAKE_REQUIRED_INCLUDES ${DUCKDB_CDC_CLIENT_INCLUDE_DIR})
  SET(CMAKE_REQUIRED_FLAGS "-fPIC -shared -Wl,--no-undefined")
  SET(CMAKE_REQUIRED_LIBRARIES ${DUCKDB_CDC_CLIENT_ARCHIVE} OpenSSL::SSL OpenSSL::Crypto
                               ZLIB::ZLIB ${CMAKE_DL_LIBS} m pthread)
  UNSET(DUCKDB_CDC_CLIENT_LINKS CACHE)
  CHECK_CXX_SOURCE_COMPILES("
    #include <mysql.h>
    #include <mariadb_rpl.h>
    int main() {
      MYSQL *client = mysql_init(nullptr);
      mysql_options(client, MARIADB_OPT_RESTRICTED_AUTH, \"mysql_native_password\");
      mariadb_rpl_close(mariadb_rpl_init_ex(client, MARIADB_RPL_VERSION));
      mysql_close(client);
      return 0;
    }" DUCKDB_CDC_CLIENT_LINKS)
  CMAKE_POP_CHECK_STATE()
  IF(NOT DUCKDB_CDC_CLIENT_LINKS)
    MESSAGE(FATAL_ERROR "DuckDB CDC needs a compatible PIC OpenSSL-built Connector/C static archive; check DUCKDB_CDC_CLIENT_INCLUDE_DIR and DUCKDB_CDC_CLIENT_ARCHIVE (GnuTLS archives are not supported by this link configuration)")
  ENDIF()
  GET_FILENAME_COMPONENT(DUCKDB_CDC_CLIENT_ARCHIVE_NAME ${DUCKDB_CDC_CLIENT_ARCHIVE} NAME)
  ADD_LIBRARY(duckdb_cdc_reader OBJECT cdc/reader.cc)
  TARGET_INCLUDE_DIRECTORIES(duckdb_cdc_reader PRIVATE ${DUCKDB_CDC_CLIENT_INCLUDE_DIR})
  duckdb_setup_target(duckdb_cdc_reader)
  TARGET_SOURCES(duckdb_cdc PRIVATE $<TARGET_OBJECTS:duckdb_cdc_reader>)
  TARGET_LINK_LIBRARIES(duckdb_cdc mariadb_private ${DUCKDB_CDC_CLIENT_ARCHIVE}
    OpenSSL::SSL OpenSSL::Crypto ZLIB::ZLIB ${CMAKE_DL_LIBS} m pthread)
  SET_PROPERTY(TARGET duckdb_cdc APPEND_STRING PROPERTY LINK_FLAGS " -Wl,--exclude-libs,${DUCKDB_CDC_CLIENT_ARCHIVE_NAME}")
  TARGET_LINK_LIBRARIES(duckdb_cdc duckdb-engine::sdk)
  duckdb_setup_target(duckdb_cdc)
  duckdb_apply_release_version(duckdb_cdc)
ENDIF()

INCLUDE("${CMAKE_CURRENT_SOURCE_DIR}/cmake/duckdb_cdc_tests.cmake")
duckdb_add_cdc_tests(${CMAKE_CURRENT_SOURCE_DIR}/cdc)

ADD_EXECUTABLE(duckdb_cdc_row_counts_test EXCLUDE_FROM_ALL
  ${CMAKE_CURRENT_SOURCE_DIR}/cdc/events.cc ${CMAKE_CURRENT_SOURCE_DIR}/cdc/ddl.cc ${CMAKE_CURRENT_SOURCE_DIR}/cdc/layout.cc ${CMAKE_CURRENT_SOURCE_DIR}/cdc/skip_ddl.cc ${CMAKE_CURRENT_SOURCE_DIR}/cdc/table_filter.cc
  ${CMAKE_CURRENT_SOURCE_DIR}/cdc/row_counts_test.cc)
TARGET_LINK_LIBRARIES(duckdb_cdc_row_counts_test ZLIB::ZLIB duckdb-engine::sdk)
SET_PROPERTY(TARGET duckdb_cdc_row_counts_test APPEND_STRING PROPERTY LINK_FLAGS " -Wl,--exclude-libs,ALL")
duckdb_setup_target(duckdb_cdc_row_counts_test)

IF(CPACK_DEBIAN_PACKAGE_DEPENDS)
  STRING(APPEND CPACK_DEBIAN_PACKAGE_DEPENDS ", ")
ENDIF()
STRING(APPEND CPACK_DEBIAN_PACKAGE_DEPENDS "mariadb-plugin-duckdb (= ${CPACK_DEBIAN_PACKAGE_VERSION})")
IF(CPACK_RPM_PACKAGE_REQUIRES)
  STRING(APPEND CPACK_RPM_PACKAGE_REQUIRES ", ")
ENDIF()
STRING(APPEND CPACK_RPM_PACKAGE_REQUIRES "MariaDB-plugin-duckdb = ${CPACK_RPM_PACKAGE_VERSION}-${CPACK_RPM_PACKAGE_RELEASE}")

SET_PROPERTY(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${DUCKDB_ENGINE_INCLUDE_DIR}/duckdb_plugin_api.h")
FILE(STRINGS "${DUCKDB_ENGINE_INCLUDE_DIR}/duckdb_plugin_api.h" _DUCKDB_CDC_API_DEFINE
  REGEX "^#define[ \t]+DUCKDB_PLUGIN_API_VERSION[ \t]+[0-9]+[Uu]?[ \t]*$")
LIST(LENGTH _DUCKDB_CDC_API_DEFINE _DUCKDB_CDC_API_COUNT)
IF(NOT _DUCKDB_CDC_API_COUNT EQUAL 1)
  MESSAGE(FATAL_ERROR "Expected one integer DUCKDB_PLUGIN_API_VERSION definition in duckdb_plugin_api.h")
ENDIF()
STRING(REGEX MATCH "[0-9]+" _DUCKDB_CDC_API_VERSION "${_DUCKDB_CDC_API_DEFINE}")
FILE(WRITE "${CMAKE_CURRENT_BINARY_DIR}/duckdb-cdc-pair.txt"
  "plugin=duckdb_cdc\nversion=${DUCKDB_PLUGIN_VERSION}\nengine=duckdb\nengine_version=${DUCKDB_PLUGIN_VERSION}\nserver=${SERVER_VERSION}\napi=${_DUCKDB_CDC_API_VERSION}\n")
INSTALL(FILES "${CMAKE_CURRENT_BINARY_DIR}/duckdb-cdc-pair.txt" DESTINATION "${INSTALL_DOCDIR}/mariadb-plugin-duckdb-cdc")
INCLUDE(CPack)
