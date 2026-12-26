#!/bin/bash

# Build the DuckDB CDC plugin against a staged engine SDK.
#
# The engine and the CDC daemon live in separate repositories. CDC never builds
# the DuckDB backend; it only needs the engine SDK (duckdb_plugin_api.h plus the
# relocatable duckdb-engine CMake package). Stage that SDK from the engine tree
# with `build.sh --sdk-prefix <dir>` and pass the same <dir> here via --sdk.

set -e
set -o pipefail

SCRIPT_DIR=$(realpath "$(dirname "$0")")
BUILD_PATH="$SCRIPT_DIR/build"
MARIADB_PREFIX="/usr"
CPUS=$(getconf _NPROCESSORS_ONLN)
BUILD_TYPE_OPTIONS=("Debug" "RelWithDebInfo")
BUILD_TYPE="RelWithDebInfo"
PKG_FORMAT_OPTIONS=("rpm" "deb" "tgz")
LAYOUT_OPTIONS=("DEB" "RPM" "STANDALONE")
SDK_DIR=""
PKG_FORMAT=""
LAYOUT=""
CLIENT_INCLUDE=""
CLIENT_ARCHIVE=""
TEST_HOOKS=false
RUN_TESTS=false

# Minimal coloured logging (this repo has no shared utils.sh).
if [[ -n "$TERM" && "$TERM" != "dumb" ]] && command -v tput &>/dev/null; then
    _C=$(tput setaf 6); _Y=$(tput setaf 3); _R=$(tput setaf 1); _G=$(tput setaf 2); _0=$(tput sgr0)
else
    _C=""; _Y=""; _R=""; _G=""; _0=""
fi
info()    { echo -e "${_C} ● $*${_0}"; }
warn()    { echo -e "${_Y} ⚠ $*${_0}"; }
success() { echo -e "${_G} ✔ $*${_0}"; }
fail()    { echo -e "${_R} ✖ $*${_0}"; exit 1; }

usage() {
    echo "Usage: $0 --sdk <dir> [options]"
    echo ""
    echo "  Required:"
    echo "  --sdk <dir>              Staged engine SDK: either the install prefix"
    echo "                           (containing share/cmake/duckdb-engine) or the"
    echo "                           directory holding duckdb-engine-config.cmake"
    echo ""
    echo "  Paths:"
    echo "  --mariadb-prefix <dir>   MariaDB plugin SDK prefix (default: $MARIADB_PREFIX)"
    echo "  --build-dir <dir>        Build directory (default: $BUILD_PATH)"
    echo "  --client-include <dir>   Connector/C headers dir (mariadb_rpl.h); overrides autodetect"
    echo "  --client-archive <file>  Connector/C PIC static archive (libmariadb.a); overrides autodetect"
    echo ""
    echo "  Build:"
    echo "  -t <type>                Build type: ${BUILD_TYPE_OPTIONS[*]} (default: $BUILD_TYPE)"
    echo "  -j <N>                   Parallel jobs (default: $CPUS)"
    echo "  -p <fmt>                 Build a package: ${PKG_FORMAT_OPTIONS[*]}"
    echo "  --layout <layout>        Install layout: ${LAYOUT_OPTIONS[*]}"
    echo "                           (default: RPM for -p rpm, STANDALONE for -p tgz, else DEB)"
    echo "  --test-hooks             Compile CDC test hooks (DUCKDB_CDC_TEST_HOOKS=ON)"
    echo "  --run-tests              Build and run the standalone CDC unit tests"
    echo "  -h, --help               Show this help"
    exit 0
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --sdk) SDK_DIR=$(realpath -m "$2"); shift ;;
        --sdk=*) SDK_DIR=$(realpath -m "${1#*=}") ;;
        --mariadb-prefix) MARIADB_PREFIX=$(realpath -m "$2"); shift ;;
        --mariadb-prefix=*) MARIADB_PREFIX=$(realpath -m "${1#*=}") ;;
        --build-dir) BUILD_PATH=$(realpath -m "$2"); shift ;;
        --build-dir=*) BUILD_PATH=$(realpath -m "${1#*=}") ;;
        --client-include) CLIENT_INCLUDE=$(realpath -m "$2"); shift ;;
        --client-include=*) CLIENT_INCLUDE=$(realpath -m "${1#*=}") ;;
        --client-archive) CLIENT_ARCHIVE=$(realpath -m "$2"); shift ;;
        --client-archive=*) CLIENT_ARCHIVE=$(realpath -m "${1#*=}") ;;
        --layout) LAYOUT="$2"; shift ;;
        --layout=*) LAYOUT="${1#*=}" ;;
        -t) BUILD_TYPE="$2"; shift ;;
        -j) CPUS="$2"; shift ;;
        -p) PKG_FORMAT="$2"; shift ;;
        --test-hooks) TEST_HOOKS=true ;;
        --run-tests) RUN_TESTS=true ;;
        -h|--help) usage ;;
        *) warn "Unknown argument: $1"; usage ;;
    esac
    shift
done

[[ -n "$SDK_DIR" ]] || fail "--sdk <dir> is required (stage it with the engine's build.sh --sdk-prefix)"

if [[ ! " ${BUILD_TYPE_OPTIONS[*]} " =~ " ${BUILD_TYPE} " ]]; then
    fail "Unsupported build type: $BUILD_TYPE (expected: ${BUILD_TYPE_OPTIONS[*]})"
fi
if [[ -n "$PKG_FORMAT" && ! " ${PKG_FORMAT_OPTIONS[*]} " =~ " ${PKG_FORMAT} " ]]; then
    fail "Unsupported package format: $PKG_FORMAT (expected: ${PKG_FORMAT_OPTIONS[*]})"
fi

# Accept either the install prefix or the config directory itself.
if [[ -f "$SDK_DIR/share/cmake/duckdb-engine/duckdb-engine-config.cmake" ]]; then
    ENGINE_CMAKE_DIR="$SDK_DIR/share/cmake/duckdb-engine"
elif [[ -f "$SDK_DIR/duckdb-engine-config.cmake" ]]; then
    ENGINE_CMAKE_DIR="$SDK_DIR"
else
    fail "No duckdb-engine SDK under $SDK_DIR (expected share/cmake/duckdb-engine/duckdb-engine-config.cmake)"
fi

# The SDK does not record the server layout and defaults to STANDALONE, which
# puts the plugin where a DEB/RPM server does not look for it.
if [[ -z "$LAYOUT" ]]; then
    case "$PKG_FORMAT" in
        rpm) LAYOUT="RPM" ;;
        tgz) LAYOUT="STANDALONE" ;;
        *)   LAYOUT="DEB" ;;
    esac
fi
if [[ ! " ${LAYOUT_OPTIONS[*]} " =~ " ${LAYOUT} " ]]; then
    fail "Unsupported layout: $LAYOUT (expected: ${LAYOUT_OPTIONS[*]})"
fi

info "Source:      $SCRIPT_DIR"
info "Engine SDK:  $ENGINE_CMAKE_DIR"
info "MariaDB:     $MARIADB_PREFIX"
info "Build dir:   $BUILD_PATH"
info "Build type:  $BUILD_TYPE"
info "Layout:      $LAYOUT"
info "Jobs:        $CPUS"
[[ -n "$PKG_FORMAT" ]] && info "Package:     $PKG_FORMAT"
[[ $TEST_HOOKS = true ]] && info "Test hooks:  ON"
echo ""

CMAKE_FLAGS=(
    -DCMAKE_BUILD_TYPE="$BUILD_TYPE"
    "-DCMAKE_PREFIX_PATH=$MARIADB_PREFIX"
    "-Dduckdb-engine_DIR=$ENGINE_CMAKE_DIR"
    -DINSTALL_LAYOUT="$LAYOUT"
    -DCMAKE_EXPORT_COMPILE_COMMANDS=1
)
[[ $TEST_HOOKS = true ]] && CMAKE_FLAGS+=(-DDUCKDB_CDC_TEST_HOOKS=ON)
[[ -n "$CLIENT_INCLUDE" ]] && CMAKE_FLAGS+=("-DDUCKDB_CDC_CLIENT_INCLUDE_DIR=$CLIENT_INCLUDE")
[[ -n "$CLIENT_ARCHIVE" ]] && CMAKE_FLAGS+=("-DDUCKDB_CDC_CLIENT_ARCHIVE=$CLIENT_ARCHIVE")
case "$PKG_FORMAT" in
    rpm) CMAKE_FLAGS+=(-DRPM=1) ;;
    deb) CMAKE_FLAGS+=(-DDEB=1) ;;
esac
if command -v ccache > /dev/null 2>&1; then
    CMAKE_FLAGS+=(-DCMAKE_C_COMPILER_LAUNCHER=ccache -DCMAKE_CXX_COMPILER_LAUNCHER=ccache)
fi

# The standalone CDC unit tests are EXCLUDE_FROM_ALL; keep the list in sync with
# cmake/duckdb_cdc_tests.cmake.
CDC_UNIT_TESTS=(
    duckdb_cdc_crc32_test duckdb_cdc_spool_test duckdb_cdc_spool_group_test
    duckdb_cdc_ddl_test duckdb_cdc_events_test duckdb_cdc_cascade_test duckdb_cdc_filter_events_test duckdb_cdc_rewrite_test
    duckdb_cdc_table_filter_test duckdb_cdc_ddl_recovery_test
    duckdb_cdc_metrics_test duckdb_cdc_plugin_api_test duckdb_cdc_server_build_test
    duckdb_cdc_row_counts_test duckdb_cdc_lock_wait_test
)

info "Configuring"
cmake "${CMAKE_FLAGS[@]}" -S "$SCRIPT_DIR" -B "$BUILD_PATH" || fail "CONFIGURE FAILED"

info "Building duckdb_cdc with $CPUS jobs"
cmake --build "$BUILD_PATH" -j "$CPUS" || fail "BUILD FAILED"
success "Built $BUILD_PATH/duckdb_cdc.so"
ln -sf "$BUILD_PATH/compile_commands.json" "$SCRIPT_DIR" 2>/dev/null || true

if [[ $RUN_TESTS = true ]]; then
    info "Building CDC unit tests"
    cmake --build "$BUILD_PATH" -j "$CPUS" --target "${CDC_UNIT_TESTS[@]}" || fail "TEST BUILD FAILED"
    for t in "${CDC_UNIT_TESTS[@]}"; do
        info "Running $t"
        "$BUILD_PATH/$t" || fail "$t FAILED"
    done
    success "CDC unit tests passed"
fi

if [[ -n "$PKG_FORMAT" ]]; then
    info "Building $PKG_FORMAT package"
    cmake --build "$BUILD_PATH" -j "$CPUS" --target package || fail "PACKAGE BUILD FAILED"
    success "Packages ready under $BUILD_PATH"
fi

success "CDC build finished"
