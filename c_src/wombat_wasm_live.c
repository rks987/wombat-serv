/* c_src/wombat_wasm_live.c -- Generic C99 / Emscripten WebAssembly Host Bridge for Wombat4 LiveView
 *
 * Links against any pure Wombat4 LiveView module compiled with `emit-c` + `-DWOMBAT_NO_MAIN`
 * whose final expression returns `makeWasmLiveHost(MyLiveApp)` (from `wlib/serv/transport.wh`).
 *
 * Compile to WebAssembly (slim embedded runtime, zero pthreads, zero OS IO):
 *   emcc -std=c99 -O2 -Wall -Wextra -Werror \
 *     -DWOMBAT_NO_MAIN -DWOMBAT_EMBEDDED \
 *     -I../wombat/runtime \
 *     build/counter_wasm.c c_src/wombat_wasm_live.c ../wombat/runtime/wombat_rt.c \
 *     -sMODULARIZE=1 -sEXPORT_NAME=WombatCounterWasm \
 *     -sEXPORTED_FUNCTIONS='["_w_wasm_live_init","_w_wasm_live_step","_w_wasm_live_body"]' \
 *     -sEXPORTED_RUNTIME_METHODS='["ccall","cwrap"]' \
 *     -sALLOW_MEMORY_GROWTH=1 -sSTACK_SIZE=2097152 \
 *     -o build/wasm/counter_wasm.js
 */

#include "wombat_rt.h"

#include <stdlib.h>
#include <string.h>

#ifdef __EMSCRIPTEN__
#include <emscripten/emscripten.h>
#define W_WASM_EXPORT EMSCRIPTEN_KEEPALIVE
#else
#define W_WASM_EXPORT
#endif

extern WRes w_program_init(int argc, char **argv);

static bool g_host_ready = false;
static bool g_sess_ready = false;
static WVal g_host_val;
static WVal g_sess_val;
static char *g_ret_buf = NULL;

static const char *set_ret_cstr(const char *s, size_t len) {
    free(g_ret_buf);
    g_ret_buf = (char *)malloc(len + 1);
    if (!g_ret_buf) return "{\"type\":\"error\",\"msg\":\"out of memory\"}";
    if (len > 0) memcpy(g_ret_buf, s, len);
    g_ret_buf[len] = '\0';
    return g_ret_buf;
}

static const char *set_ret_err(const char *msg) {
    const char *m = msg ? msg : "wombat wasm error";
    size_t n = strlen(m);
    free(g_ret_buf);
    g_ret_buf = (char *)malloc(n + 40);
    if (!g_ret_buf) return "{\"type\":\"error\",\"msg\":\"oom\"}";
    memcpy(g_ret_buf, "{\"type\":\"error\",\"msg\":\"", 23);
    size_t pos = 23;
    for (size_t i = 0; i < n; i++) {
        char c = m[i];
        if (c == '"' || c == '\\') c = '\'';
        g_ret_buf[pos++] = c;
    }
    memcpy(g_ret_buf + pos, "\"}", 3);
    return g_ret_buf;
}

static bool ensure_host(const char **err_out) {
    if (g_host_ready) return true;
    WRes r = w_program_init(0, NULL);
    if (!r.ok) {
        *err_out = r.err ? r.err : "w_program_init failed";
        return false;
    }
    g_host_val = r.val;
    w_rc_inc(g_host_val);
    g_host_ready = true;
    return true;
}

W_WASM_EXPORT const char *w_wasm_live_init(const char *params_json) {
    const char *err = NULL;
    if (!ensure_host(&err)) return set_ret_err(err);

    WRes mfn = w_field_get(g_host_val, ".mountJson");
    if (!mfn.ok) return set_ret_err(mfn.err);

    const char *pj = params_json ? params_json : "{}";
    WVal arg = w_str_new(pj, strlen(pj));
    WRes r = w_call(mfn.val, arg);
    w_rc_dec(arg);
    if (!r.ok) return set_ret_err(r.err);

    WRes dr = w_deref(r.val);
    if (!dr.ok || dr.val.tag != W_TUPLE || dr.val.as.tup->len != 2) {
        return set_ret_err("mountJson did not return (LiveSession, String)");
    }
    WVal next_sess = dr.val.as.tup->items[0];
    WVal json_val = dr.val.as.tup->items[1];
    if (json_val.tag != W_STR) return set_ret_err("mountJson frame is not String");

    w_rc_inc(next_sess);
    if (g_sess_ready) w_rc_dec(g_sess_val);
    g_sess_val = next_sess;
    g_sess_ready = true;

    return set_ret_cstr(json_val.as.str->data, json_val.as.str->len);
}

W_WASM_EXPORT const char *w_wasm_live_step(const char *line_json) {
    if (!g_sess_ready) {
        (void)w_wasm_live_init("{}");
        if (!g_sess_ready) return set_ret_err("session not initialized");
    }

    WRes sfn = w_field_get(g_host_val, ".stepJson");
    if (!sfn.ok) return set_ret_err(sfn.err);

    const char *lj = line_json ? line_json : "";
    WVal lstr = w_str_new(lj, strlen(lj));
    WVal pair = w_pair(g_sess_val, lstr);
    WRes r = w_call(sfn.val, pair);
    w_rc_dec(pair);
    w_rc_dec(lstr);
    if (!r.ok) return set_ret_err(r.err);

    WRes dr = w_deref(r.val);
    if (!dr.ok || dr.val.tag != W_TUPLE || dr.val.as.tup->len != 2) {
        return set_ret_err("stepJson did not return (LiveSession, String)");
    }
    WVal next_sess = dr.val.as.tup->items[0];
    WVal resp_val = dr.val.as.tup->items[1];
    if (resp_val.tag != W_STR) return set_ret_err("stepJson frame is not String");

    w_rc_inc(next_sess);
    w_rc_dec(g_sess_val);
    g_sess_val = next_sess;

    return set_ret_cstr(resp_val.as.str->data, resp_val.as.str->len);
}

W_WASM_EXPORT const char *w_wasm_live_body(void) {
    if (!g_sess_ready) return set_ret_err("session not initialized");
    WRes rfn = w_field_get(g_host_val, ".renderBody");
    if (!rfn.ok) return set_ret_err(rfn.err);
    WRes r = w_call(rfn.val, g_sess_val);
    if (!r.ok) return set_ret_err(r.err);
    WRes dr = w_deref(r.val);
    if (!dr.ok || dr.val.tag != W_STR) return set_ret_err("renderBody did not return String");
    return set_ret_cstr(dr.val.as.str->data, dr.val.as.str->len);
}
