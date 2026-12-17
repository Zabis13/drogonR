// drogonR — entry-point registration with R.

#define R_NO_REMAP
#include <R.h>
#include <Rinternals.h>
#include <R_ext/Rdynload.h>

#include <drogon/drogon.h>
#include <drogon/version.h>

#include "r_bridge.h"
#include "json_writer.h"

// Forward — defined in r_dispatcher.cpp. We avoid including <later_api.h>
// anywhere in the package: it instantiates a static initializer that
// would resolve later::execLaterNative2 at DLL-load time, which races
// R CMD check phases that load our namespace before later's DLL.
extern "C" SEXP drogonR_init_later(void);

extern "C" {

SEXP drogonR_smoke(void) {
    int threads = drogon::app().getThreadNum();
    return Rf_ScalarInteger(threads);
}

SEXP drogonR_drogon_version(void) {
    return Rf_mkString(DROGON_VERSION);
}

static const R_CallMethodDef CallEntries[] = {
    {"drogonR_smoke",           (DL_FUNC) &drogonR_smoke,           0},
    {"drogonR_drogon_version",  (DL_FUNC) &drogonR_drogon_version,  0},
    {"drogonR_init_later",      (DL_FUNC) &drogonR_init_later,      0},
    {"drogonR_validate_host",   (DL_FUNC) &drogonR_validate_host,   1},
    {"drogonR_server_start",    (DL_FUNC) &drogonR_server_start,    6},
    {"drogonR_server_stop",     (DL_FUNC) &drogonR_server_stop,     0},
    {"drogonR_server_running",  (DL_FUNC) &drogonR_server_running,  0},
    {"drogonR_reset_fork_state",(DL_FUNC) &drogonR_reset_fork_state,0},
    {"drogonR_register_route",     (DL_FUNC) &drogonR_register_route,     5},
    {"drogonR_register_static",    (DL_FUNC) &drogonR_register_static,    2},
    {"drogonR_register_rate_limits", (DL_FUNC) &drogonR_register_rate_limits, 1},
    {"drogonR_set_bandwidth", (DL_FUNC) &drogonR_set_bandwidth, 2},
    {"drogonR_resolve_ccallable",  (DL_FUNC) &drogonR_resolve_ccallable,  2},
    {"drogonR_register_cpp_route", (DL_FUNC) &drogonR_register_cpp_route, 5},
    {"drogonR_register_cpp_stream_route",
        (DL_FUNC) &drogonR_register_cpp_stream_route, 6},
    {"drogonR_clear_routes",       (DL_FUNC) &drogonR_clear_routes,       0},
    {"drogonR_register_ws",        (DL_FUNC) &drogonR_register_ws,        4},
    {"drogonR_register_ws_cpp",    (DL_FUNC) &drogonR_register_ws_cpp,    5},
    {"drogonR_ws_send",            (DL_FUNC) &drogonR_ws_send,            3},
    {"drogonR_ws_close",           (DL_FUNC) &drogonR_ws_close,           1},
    {"drogonR_ws_join",            (DL_FUNC) &drogonR_ws_join,            2},
    {"drogonR_ws_leave",           (DL_FUNC) &drogonR_ws_leave,           2},
    {"drogonR_ws_broadcast",       (DL_FUNC) &drogonR_ws_broadcast,       3},
    {"drogonR_ws_connect",         (DL_FUNC) &drogonR_ws_connect,         5},
    {"drogonR_ws_client_send",     (DL_FUNC) &drogonR_ws_client_send,     3},
    {"drogonR_ws_client_close",    (DL_FUNC) &drogonR_ws_client_close,    1},
    {"drogonR_ws_shutdown",        (DL_FUNC) &drogonR_ws_shutdown,        0},
    {"drogonR_has_ssl",            (DL_FUNC) &drogonR_has_ssl,            0},
    {"drogonR_to_json",         (DL_FUNC) &drogonR_to_json,         2},
    {NULL, NULL, 0}
};

void R_init_drogonR(DllInfo *dll) {
    R_registerRoutines(dll, NULL, CallEntries, NULL, NULL);
    // Cast: <windows.h> (pulled in transitively by drogon/drogon.h on Windows)
    // defines FALSE as an int macro, which gcc13 rejects when passed where
    // Rboolean is expected.
    R_useDynamicSymbols(dll, (Rboolean) FALSE);
}

} // extern "C"
